import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/auth/repositories/session_repository.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/preference/seerr_preferences.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockClient extends Mock implements MediaServerClient {}

class _MockSessionRepository extends Mock implements SessionRepository {}

/// Serves the plugin endpoints sign-in touches and records every request.
class _RecordingAdapter implements HttpClientAdapter {
  final List<String> requests = [];

  /// Holds the profile read, standing in for the calls sign-in waits on.
  Duration resolveDelay = Duration.zero;
  bool failRead = false;
  bool? seerrEnabled;
  void Function()? onRead;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add('${options.method} $path');

    if (path.contains('/Moonfin/Settings/Resolved/') &&
        resolveDelay > Duration.zero) {
      await Future<void>.delayed(resolveDelay);
    }

    Map<String, dynamic>? body;
    if (path.endsWith('/Moonfin/Ping')) {
      body = {'installed': true, 'settingsSyncEnabled': true};
    } else if (path.endsWith('/Moonfin/Seerr/Config')) {
      body = {'enabled': true, 'userEnabled': seerrEnabled};
    } else if (path.contains('/Settings/Resolved/')) {
      onRead?.call();
      if (failRead) return ResponseBody.fromString('', 503);
      body = {};
    } else if (path.contains('/Moonfin/Settings/')) {
      body = {};
    }

    if (body == null) {
      return ResponseBody.fromString('', 404);
    }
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

  late _RecordingAdapter adapter;
  late UserPreferences prefs;
  late PluginSyncService service;
  late _MockClient client;

  List<String> profilePosts() => adapter.requests
      .where((r) => r.startsWith('POST') && r.contains('/Settings/Profile/'))
      .toList();

  /// Waits out the 1000ms push debounce plus slack.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 1400));

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    PlatformDetection.setTvMode(false);
    SharedPreferences.setMockInitialValues({'pref_last_server_id': 'srv1'});
    final store = PreferenceStore();
    await store.init();
    prefs = UserPreferences(store);

    final session = _MockSessionRepository();
    when(() => session.activeUserId).thenReturn('user1');
    GetIt.instance.registerSingleton<SeerrPreferences>(
      SeerrPreferences(store, session),
    );

    client = _MockClient();
    when(() => client.userId).thenReturn('user1');
    when(() => client.baseUrl).thenReturn('http://plugin.test');
    when(() => client.accessToken).thenReturn('token');
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    when(() => client.deviceInfo).thenReturn(
      const DeviceInfo(
        id: 'dev1',
        name: 'test',
        appName: 'moonfin',
        appVersion: '0.0.0',
      ),
    );

    adapter = _RecordingAdapter();
    final dio = Dio();
    dio.httpClientAdapter = adapter;
    service = PluginSyncService(prefs, store, dio: dio);

    await prefs.set(UserPreferences.pluginSyncEnabled, true);
    expect(await service.refreshAvailability(client), isTrue);
    GetIt.instance.registerSingleton<MediaServerClient>(client);
    adapter.requests.clear();
  });

  tearDown(() async {
    service.dispose();
    PlatformDetection.setTvMode(null);
    debugDefaultTargetPlatformOverride = null;
    await GetIt.instance.reset();
  });

  // Sign-in reads the server profile behind the calls ahead of it, so a setting
  // changed in that window would push local state up first and overwrite the
  // stored profile along with the rows it defines.
  test('a change during sign in waits for the server profile', () async {
    adapter.resolveDelay = const Duration(milliseconds: 2500);
    unawaited(service.syncOnLogin(client, serverId: 'srv1'));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    await prefs.set(UserPreferences.use24HourClock, true);
    await settle();

    expect(
      profilePosts(),
      isEmpty,
      reason: 'pushed before sign-in had read the server profile',
    );
  });

  test('an edit after a read and a routine ping still pushes', () async {
    await service.pullLatestSettings(client);
    await service.refreshAvailability(client);
    await prefs.set(UserPreferences.use24HourClock, true);
    await settle();

    expect(profilePosts(), ['POST /Moonfin/Settings/Profile/mobile']);
  });

  test('a service refresh cannot upload an unread profile', () async {
    adapter.seerrEnabled = true;
    await service.refreshAvailability(client);
    expect(prefs.get(UserPreferences.seerrEnabled), isTrue);
    await settle();
    expect(profilePosts(), isEmpty);
  });

  test('a failed read cannot authorize a timer or a direct push', () async {
    adapter.failRead = true;
    await service.syncOnLogin(client, serverId: 'srv1');
    await prefs.set(UserPreferences.use24HourClock, true);
    await service.pushSettings(client);
    await service.pushSettings(client, force: true);
    await settle();
    expect(profilePosts(), isEmpty);

    adapter.failRead = false;
    await service.pullLatestSettings(client);
    await prefs.set(UserPreferences.use24HourClock, false);
    await service.pushSettings(client);
    expect(profilePosts(), ['POST /Moonfin/Settings/Profile/mobile']);
  });

  test('a queued edit cannot follow a different account or server', () async {
    await service.pullLatestSettings(client);
    await prefs.set(UserPreferences.use24HourClock, true);
    when(() => client.userId).thenReturn('user2');
    await service.pushSettings(client);
    await settle();
    expect(profilePosts(), isEmpty);

    await service.pullLatestSettings(client);
    await prefs.set(UserPreferences.use24HourClock, false);
    when(() => client.baseUrl).thenReturn('http://another.test');
    await service.pushSettings(client);
    expect(profilePosts(), isEmpty);
  });

  test('a read for the previous user cannot arm a new session', () async {
    adapter.onRead = () => when(() => client.userId).thenReturn('user2');
    await service.pullLatestSettings(client);
    await prefs.set(UserPreferences.use24HourClock, true);
    await service.pushSettings(client);
    expect(profilePosts(), isEmpty);
  });

  test('signing back in cannot reuse a read from before logout', () async {
    adapter.onRead = () {
      service.resetState();
      adapter.onRead = null;
    };
    final read = await service.pullSettingsForProfile(client, profile: 'mobile');
    expect(read, isFalse);
    await service.refreshAvailability(client);
    await prefs.set(UserPreferences.use24HourClock, true);
    await service.pushSettings(client);
    expect(profilePosts(), isEmpty);
  });

  test('losing the device signal blocks a pending mobile upload', () async {
    await service.pullLatestSettings(client);
    await prefs.set(UserPreferences.use24HourClock, true);
    PlatformDetection.setTvMode(null);
    await service.pushSettings(client);
    await settle();
    expect(profilePosts(), isEmpty);
  });

  test('an explicit profile copy does not authorize automatic uploads', () async {
    await service.pushSettingsForProfile(client, profile: 'mobile', force: true);
    expect(profilePosts(), ['POST /Moonfin/Settings/Profile/mobile']);
    await prefs.set(UserPreferences.use24HourClock, true);
    await service.pushSettings(client);
    expect(profilePosts(), hasLength(1));
  });

  test('an Android engine with no TV signal cannot sync a guessed layout', () async {
    PlatformDetection.setTvMode(null);
    expect(service.syncProfile, 'mobile');
    await service.pullLatestSettings(client);
    await service.pushSettingsForProfile(client, profile: 'mobile', force: true);
    expect(adapter.requests.where((s) => s.contains('/Settings/')), isEmpty);

    PlatformDetection.setTvMode(true);
    await service.pullLatestSettings(client);
    adapter.requests.clear();
    await prefs.set(UserPreferences.use24HourClock, true);
    await service.pushSettings(client);
    expect(profilePosts(), ['POST /Moonfin/Settings/Profile/tv']);

    PlatformDetection.setTvMode(false);
    await service.pushSettings(client);
    expect(profilePosts(), ['POST /Moonfin/Settings/Profile/tv']);
  });

  group('sync profile', () {
    test('follows the device profile until one is picked', () {
      expect(service.syncProfile, service.currentDeviceProfile);
    });

    test('picking a profile pushes nothing by itself', () async {
      await service.setSyncProfile('global');
      await settle();

      expect(profilePosts(), isEmpty);
    });

    test('a write to an unsynced preference after a pick pushes nothing', () async {
      await service.setSyncProfile('global');
      await prefs.set(UserPreferences.setupWizardVersionForServer('srv1'), 2);
      await settle();

      expect(profilePosts(), isEmpty);
    });

    test('a picked profile takes edits only after its own read', () async {
      await service.pullLatestSettings(client);
      await service.setSyncProfile('global');

      expect(prefs.get(UserPreferences.pluginSyncProfile), 'global');
      expect(service.syncProfile, 'global');

      await prefs.set(UserPreferences.use24HourClock, true);
      await service.pushSettings(client);
      expect(profilePosts(), isEmpty);
      await service.pullLatestSettings(client);
      await prefs.set(UserPreferences.use24HourClock, false);
      await settle();

      expect(profilePosts(), ['POST /Moonfin/Settings/Profile/global']);
    });

    test('picking the device profile goes back to following it', () async {
      await service.setSyncProfile('global');
      await service.setSyncProfile(service.currentDeviceProfile);

      expect(prefs.get(UserPreferences.pluginSyncProfile), isEmpty);
      expect(service.syncProfile, service.currentDeviceProfile);
    });

    test('an unknown stored profile falls back to the device', () async {
      await prefs.set(UserPreferences.pluginSyncProfile, 'roku');

      expect(service.syncProfile, service.currentDeviceProfile);
    });

    test('sign in and server updates read the picked profile', () async {
      await service.setSyncProfile('global');

      await service.syncOnLogin(client, serverId: 'srv1');
      await service.handleServerEvent(client, {'type': 'settingsUpdated'});

      final reads = adapter.requests
          .where((r) => r.contains('/Moonfin/Settings/Resolved/'))
          .toList();
      expect(reads, [
        'GET /Moonfin/Settings/Resolved/global',
        'GET /Moonfin/Settings/Resolved/global',
      ]);
    });
  });
}
