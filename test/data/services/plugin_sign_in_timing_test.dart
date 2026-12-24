import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/auth/repositories/session_repository.dart';
import 'package:moonfin/data/repositories/seerr_repository.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/preference/seerr_preferences.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockClient extends Mock implements MediaServerClient {}

class _MockSessionRepository extends Mock implements SessionRepository {}

class _MockSeerrRepository extends Mock implements SeerrRepository {}

/// Answers the plugin, except for the settings stream, which stays open
/// without sending anything the way a server holding back its first flush
/// does.
class _PluginAdapter implements HttpClientAdapter {
  final streamRequested = Completer<void>();
  final profileRequested = Completer<void>();
  Completer<void>? profileGate;
  Completer<void>? pingRequested;
  Completer<void>? pingGate;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    if (path.endsWith('/Moonfin/Settings/Stream')) {
      if (!streamRequested.isCompleted) streamRequested.complete();
      return Completer<ResponseBody>().future;
    }
    Map<String, dynamic>? body;
    if (path.endsWith('/Moonfin/Ping')) {
      if (pingRequested?.isCompleted == false) pingRequested!.complete();
      await pingGate?.future;
      body = {'installed': true, 'settingsSyncEnabled': true};
    } else if (path.contains('/Moonfin/Settings/Resolved/')) {
      if (!profileRequested.isCompleted) profileRequested.complete();
      await profileGate?.future;
      body = {'use24HourClock': true};
    } else if (path.contains('/Moonfin/Settings/')) {
      body = {};
    }
    if (body == null) return ResponseBody.fromString('', 404);
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late PluginSyncService service;
  late UserPreferences prefs;
  late PreferenceStore store;
  late _MockClient client;
  late _MockSeerrRepository seerr;
  late _PluginAdapter adapter;
  late bool seerrSignedIn;

  Future<void> signInToSeerr() => seerr.bootstrapMoonfinSso(
    jellyfinBaseUrl: any(named: 'jellyfinBaseUrl'),
    jellyfinToken: any(named: 'jellyfinToken'),
    username: any(named: 'username'),
    password: any(named: 'password'),
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'pref_last_server_id': 'srv1',
      'pref_last_user_id': 'user1',
    });
    store = PreferenceStore();
    await store.init();
    prefs = UserPreferences(store);

    final session = _MockSessionRepository();
    when(() => session.activeUserId).thenReturn('user1');
    GetIt.instance.registerSingleton<SeerrPreferences>(
      SeerrPreferences(store, session),
    );

    client = _MockClient();
    when(() => client.baseUrl).thenReturn('http://plugin.test');
    when(() => client.accessToken).thenReturn('token');
    when(() => client.userId).thenReturn('user1');
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    when(() => client.deviceInfo).thenReturn(
      const DeviceInfo(
        id: 'dev1',
        name: 'test',
        appName: 'moonfin',
        appVersion: '0.0.0',
      ),
    );
    GetIt.instance.registerSingleton<MediaServerClient>(client);

    seerr = _MockSeerrRepository();
    seerrSignedIn = false;
    when(
      () => seerr.ensureInitialized(force: any(named: 'force')),
    ).thenAnswer((_) async {});
    when(() => seerr.isAvailable).thenAnswer((_) => seerrSignedIn);
    when(signInToSeerr).thenAnswer((_) async => seerrSignedIn = true);
    GetIt.instance.registerLazySingletonAsync<SeerrRepository>(
      () async => seerr,
    );

    adapter = _PluginAdapter();
    final dio = Dio()..httpClientAdapter = adapter;
    service = PluginSyncService(prefs, store, dio: dio);
    await prefs.set(UserPreferences.pluginSyncEnabled, true);
  });

  tearDown(() async {
    service.dispose();
    await GetIt.instance.reset();
  });

  test('sign-in finishes without waiting on the settings stream', () async {
    await prefs.set(UserPreferences.use24HourClock, false);
    service.dispose();
    fakeAsync((clock) {
      final dio = Dio()..httpClientAdapter = adapter;
      service = PluginSyncService(prefs, store, dio: dio);
      final release = adapter.profileGate = Completer<void>();
      var completed = false;
      unawaited(service.syncOnLogin(client, serverId: 'srv1').then((_) {
        completed = true;
      }));

      clock.elapse(Duration.zero);
      expect(adapter.profileRequested.isCompleted, isTrue);
      expect(adapter.streamRequested.isCompleted, isFalse);
      expect(completed, isFalse);

      release.complete();
      clock.elapse(Duration.zero);
      expect(adapter.streamRequested.isCompleted, isTrue);
      expect(completed, isTrue);
      final clockKey = UserPreferences.use24HourClock.key;
      expect(store.getBool('${clockKey}_srv1_user1'), isTrue);
      expect(store.getBool(clockKey), isNull);
    });
  });

  test('a live Seerr session skips signing in again', () async {
    expect(await service.refreshAvailability(client), isTrue);
    seerrSignedIn = true;

    expect(await service.configureSeerr(client), isFalse);
    verifyNever(signInToSeerr);
  });

  test('a settings event survives the refresh after Seerr signs in', () async {
    expect(await service.refreshAvailability(client), isTrue);
    final pingRequested = adapter.pingRequested = Completer<void>();
    final releasePing = adapter.pingGate = Completer<void>();
    final signingIn = service.configureSeerr(client);
    await pingRequested.future.timeout(const Duration(seconds: 3));
    expect(seerrSignedIn, isTrue);
    expect(service.pluginAvailable, isFalse);

    final updating = service.handleServerEvent(client, {'type': 'settingsUpdated'});
    await pumpEventQueue();
    expect(adapter.profileRequested.isCompleted, isFalse);
    releasePing.complete();

    expect(await signingIn, isTrue);
    await updating;
    expect(adapter.profileRequested.isCompleted, isTrue);
    expect(prefs.get(UserPreferences.use24HourClock), isTrue);
  });

  test('signing in to Seerr asks the home to load its rows again', () async {
    expect(await service.refreshAvailability(client), isTrue);

    expect(await service.configureSeerr(client), isTrue);
    verify(signInToSeerr).called(1);
  });
}
