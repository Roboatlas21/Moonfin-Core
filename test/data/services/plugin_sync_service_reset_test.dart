import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/auth/repositories/session_repository.dart';
import 'package:moonfin/data/services/incomplete_recordings_service.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/preference/seerr_preferences.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _MockClient extends Mock implements MediaServerClient {}

class _MockSessionRepository extends Mock implements SessionRepository {}

class _ResetStore extends InMemorySharedPreferencesStore {
  _ResetStore() : super.withData({'flutter.pref_last_server_id': 'srv1'});

  String? failClearKey;
  String? failCopyKey;
  int refusedCopyWrites = 0;
  bool failRemove = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key == failCopyKey) {
      refusedCopyWrites++;
      return false;
    }
    if (key == failClearKey && value is List && value.isEmpty) {
      throw StateError('Platform could not persist the clear');
    }
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) async {
    if (key == failClearKey && failRemove) return false;
    return super.remove(key);
  }
}

class _ResetPreferences extends UserPreferences {
  _ResetPreferences(super.store);

  bool failPinClear = false;

  @override
  Future<void> clearSavedGuidePins({required String? accountScope}) {
    if (failPinClear) throw StateError('Could not save the cleared pins');
    return super.clearSavedGuidePins(accountScope: accountScope);
  }
}

/// Serves canned plugin responses and records every request, so the tests can
/// assert exactly which calls the reset made.
class _RecordingAdapter implements HttpClientAdapter {
  final List<String> requests = [];
  Map<String, dynamic>? postedProfile;
  List<String>? acceptedPins;
  Completer<void>? profilePosted;

  /// Body returned for the Resolved endpoint, replaceable per test.
  Map<String, dynamic> resolvedProfile = {};

  /// Set when the server should refuse to delete.
  bool failDeletes = false;
  bool? deleteFailedToConnect;
  Future<void> Function(String method, String path)? beforeResponse;

  /// Set when nothing is left to resolve after a delete.
  bool failResolved = false;

  /// What the ping says about incomplete recordings.
  bool incompleteRecordingsSupported = false;

  /// The notification choices the server keeps for the user.
  Map<String, dynamic> notificationPrefs = {};

  /// Set when the server should refuse to save notification choices.
  bool failNotificationPosts = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add('${options.method} $path');
    await beforeResponse?.call(options.method, path);

    if (options.method == 'DELETE') {
      if (deleteFailedToConnect case final bool failedToConnect) {
        throw DioException.connectionError(
          requestOptions: options,
          reason: 'Simulated connection failure',
          error: failedToConnect
              ? const SocketException('Host lookup failed')
              : const HttpException('Connection closed before full header was received'),
        );
      }
      return ResponseBody.fromString('', failDeletes ? 500 : 200);
    }

    Map<String, dynamic>? body;
    if (path.endsWith('/Moonfin/Notifications/Prefs')) {
      if (options.method == 'POST') {
        return ResponseBody.fromString('', failNotificationPosts ? 500 : 204);
      }
      body = notificationPrefs;
    } else if (path.endsWith('/Moonfin/Ping')) {
      body = {
        'installed': true,
        'settingsSyncEnabled': true,
        'incompleteRecordingsSupported': incompleteRecordingsSupported,
      };
    } else if (path.contains('/Moonfin/Settings/Resolved/')) {
      body = failResolved ? null : resolvedProfile;
    } else if (path.contains('/Moonfin/Settings/Profile/')) {
      if (options.method == 'POST') {
        postedProfile = options.data['profile'];
        if (profilePosted?.isCompleted == false) profilePosted!.complete();
      }
      body = {
        if (options.data?['liveTvSavedFilterChange'] != null && acceptedPins != null)
          'liveTvSavedFilters': acceptedPins,
      };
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
  late _ResetPreferences prefs;
  late _ResetStore platformStore;
  late PluginSyncService service;
  late _MockClient client;

  int postCount() => adapter.requests
      .where((r) => r.startsWith('POST') && r.contains('/Settings/Profile/'))
      .length;

  /// Waits out the 1000ms push debounce plus slack.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 1400));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    platformStore = _ResetStore();
    SharedPreferencesStorePlatform.instance = platformStore;
    final store = PreferenceStore();
    await store.init();
    prefs = _ResetPreferences(store);

    final session = _MockSessionRepository();
    when(() => session.activeUserId).thenReturn('user1');
    GetIt.instance.registerSingleton<SeerrPreferences>(
      SeerrPreferences(store, session),
    );

    client = _MockClient();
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
    await GetIt.instance.reset();
  });

  test('a device profile reset deletes it and reloads what is left', () async {
    final ok = await service.resetProfileToDefaults(client, profile: 'desktop');

    expect(ok, isTrue);
    expect(
      adapter.requests,
      containsAllInOrder([
        'DELETE /Moonfin/Settings/Profile/desktop',
        'GET /Moonfin/Settings/Resolved/desktop',
      ]),
    );
  });

  test('resetting global deletes the whole settings file', () async {
    final ok = await service.resetProfileToDefaults(client, profile: 'global');

    expect(ok, isTrue);
    expect(adapter.requests, contains('DELETE /Moonfin/Settings'));
  });

  test('only a successful global reset discards pending guide pins', () async {
    const pins = ['group:Sports'];
    const edits = ['add:group:Sports'];
    const otherPins = ['group:News'];
    const otherEdits = ['add:group:News'];
    await prefs.set(UserPreferences.lastUserId, 'other');
    await prefs.set(UserPreferences.liveTvSavedFilters, otherPins);
    await prefs.set(UserPreferences.liveTvSavedFilterChanges, otherEdits);
    await prefs.set(UserPreferences.lastUserId, 'user1');
    await prefs.set(UserPreferences.liveTvSavedFilters, pins);
    await prefs.set(UserPreferences.liveTvSavedFilterChanges, edits);
    adapter.failDeletes = true;
    expect(
      await service.resetProfileToDefaults(client, profile: 'global'),
      isFalse,
    );
    adapter.failDeletes = false;
    expect(await service.resetProfileToDefaults(client, profile: 'desktop'), isTrue);
    expect(adapter.requests, contains('DELETE /Moonfin/Settings/Profile/desktop'));
    expect(prefs.get(UserPreferences.liveTvSavedFilters), pins);
    expect(prefs.get(UserPreferences.liveTvSavedFilterChanges), edits);
    adapter.requests.clear();
    adapter.resolvedProfile = {
      'liveTvSavedFilters': ['group:Admin'],
    };
    expect(
      await service.resetProfileToDefaults(client, profile: 'global'),
      isTrue,
    );
    expect(prefs.get(UserPreferences.liveTvSavedFilters), ['group:Admin']);
    expect(prefs.get(UserPreferences.liveTvSavedFilterChanges), isEmpty);
    expect(adapter.requests.where((r) => r.startsWith('POST')), isEmpty);
    await prefs.set(UserPreferences.lastUserId, 'other');
    expect(prefs.get(UserPreferences.liveTvSavedFilters), otherPins);
    expect(prefs.get(UserPreferences.liveTvSavedFilterChanges), otherEdits);
  });

  test('a changed setting is back to its default afterwards', () async {
    await prefs.set(UserPreferences.use24HourClock, true);
    expect(prefs.get(UserPreferences.use24HourClock), isTrue);

    await service.resetProfileToDefaults(client, profile: 'desktop');

    expect(prefs.get(UserPreferences.use24HourClock), isFalse);
  });

  test('what the server still resolves lands on top of the defaults', () async {
    adapter.resolvedProfile = {'use24HourClock': true};

    await service.resetProfileToDefaults(client, profile: 'desktop');

    expect(prefs.get(UserPreferences.use24HourClock), isTrue);
  });

  test('the reset never pushes the cleared settings back', () async {
    await prefs.set(UserPreferences.use24HourClock, true);
    await service.resetProfileToDefaults(client, profile: 'desktop');
    await settle();

    expect(postCount(), 0);
  });

  test('a failed local pin clear does not undo a confirmed global delete', () async {
    final deleteStarted = Completer<void>();
    final releaseDelete = Completer<void>();
    adapter.beforeResponse = (method, path) async {
      if (method != 'DELETE') return;
      deleteStarted.complete();
      await releaseDelete.future;
    };
    prefs.failPinClear = true;
    final reset = service.resetProfileToDefaults(client, profile: 'global');
    await deleteStarted.future;
    await prefs.set(UserPreferences.use24HourClock, true);
    await settle();
    releaseDelete.complete();

    expect(await reset, isFalse);
    await settle();
    expect(adapter.requests, contains('DELETE /Moonfin/Settings'));
    expect(postCount(), 0);
  });

  for (final pref in [
    UserPreferences.liveTvSavedFilters,
    UserPreferences.liveTvSavedFilterChanges,
  ]) {
    test('a global reset still clears visible pins when writing ${pref.key} fails', () async {
      await prefs.set(UserPreferences.lastUserId, 'user1');
      await prefs.set(UserPreferences.liveTvSavedFilters, ['group:News']);
      await prefs.set(UserPreferences.liveTvSavedFilterChanges, ['add:group:News']);
      var visible = prefs.get(UserPreferences.liveTvSavedFilters);
      prefs.addListener(() => visible = prefs.get(UserPreferences.liveTvSavedFilters));
      adapter.beforeResponse = (method, _) async {
        if (method == 'DELETE') {
          platformStore.failClearKey = 'flutter.${prefs.getEffectivePreference(pref).key}';
          platformStore.failRemove = true;
        }
      };

      expect(await service.resetProfileToDefaults(client, profile: 'global'), isFalse);

      expect(visible, isEmpty);
      expect(prefs.get(UserPreferences.liveTvSavedFilterChanges), isEmpty);
    });
  }

  test('a successful global reset does not replay a cleared shortcut after reload', () async {
    await prefs.set(UserPreferences.lastUserId, 'user1');
    const queue = UserPreferences.liveTvSavedFilterChanges;
    await prefs.set(queue, ['add:group:News']);
    platformStore.failClearKey = 'flutter.${prefs.getEffectivePreference(queue).key}';

    final reset = await service.resetProfileToDefaults(client, profile: 'global');
    await (await SharedPreferences.getInstance()).reload();

    expect(prefs.get(queue), isEmpty);
    await service.retryPendingGuidePins(client);
    expect(postCount(), 0);
    expect(reset, isTrue);
  });

  test('a global reset cannot replay old pins when storage fails after the delete starts', () async {
    await prefs.set(UserPreferences.lastUserId, 'user1');
    const queue = UserPreferences.liveTvSavedFilterChanges;
    await prefs.set(queue, ['add:group:News']);
    adapter.beforeResponse = (method, _) async {
      if (method == 'DELETE') {
        platformStore.failClearKey = 'flutter.${prefs.getEffectivePreference(queue).key}';
        platformStore.failRemove = true;
      }
    };

    await service.resetProfileToDefaults(client, profile: 'global');
    await (await SharedPreferences.getInstance()).reload();

    expect(adapter.requests, contains('DELETE /Moonfin/Settings'));
    expect(prefs.get(queue), isEmpty);
    await service.retryPendingGuidePins(client);
    expect(postCount(), 0);
  });

  test('a reset leaves the server alone when the queue cannot be made safe', () async {
    await prefs.set(UserPreferences.lastUserId, 'user1');
    const queue = UserPreferences.liveTvSavedFilterChanges;
    const pending = ['add:group:News'];
    await prefs.set(queue, pending);
    platformStore.failClearKey = 'flutter.${prefs.getEffectivePreference(queue).key}';
    platformStore.failRemove = true;

    expect(await service.resetProfileToDefaults(client, profile: 'global'), isFalse);
    await (await SharedPreferences.getInstance()).reload();

    expect(adapter.requests, isNot(contains('DELETE /Moonfin/Settings')));
    expect(prefs.get(queue), pending);
  });

  for (final failedToConnect in [true, false]) {
    test('a reset with no reply restores pins only if unsent ($failedToConnect)', () async {
      await prefs.set(UserPreferences.lastUserId, 'user1');
      const queue = UserPreferences.liveTvSavedFilterChanges;
      const pending = ['add:group:News'];
      await prefs.set(queue, pending);
      adapter.deleteFailedToConnect = failedToConnect;

      expect(await service.resetProfileToDefaults(client, profile: 'global'), isFalse);
      await (await SharedPreferences.getInstance()).reload();

      expect(prefs.get(queue), failedToConnect ? pending : isEmpty);
    });
  }

  test('a confirmed delete invalidates the saved snapshot even if local cleanup fails', () async {
    await service.pushSettings(client, force: true);
    prefs.failPinClear = true;
    expect(await service.resetProfileToDefaults(client, profile: 'global'), isFalse);
    await prefs.set(UserPreferences.use24HourClock, true);
    await prefs.set(UserPreferences.use24HourClock, false);
    await service.pushSettings(client);

    expect(postCount(), 2);
  });

  test('a refused platform write stops a pin upload', () async {
    await prefs.set(UserPreferences.lastUserId, 'user1');
    const queue = UserPreferences.liveTvSavedFilterChanges;
    platformStore.failCopyKey = 'flutter.${prefs.getEffectivePreference(queue).key}';

    await expectLater(service.changePinnedGuideFilter(client, filter: 'group:News'), throwsStateError);

    expect(postCount(), 0);
    expect(prefs.get(queue), isEmpty);
    expect(prefs.get(UserPreferences.liveTvSavedFilters), isEmpty);
  });

  test('a failed local pin acknowledgement keeps restore protection', () async {
    await prefs.set(UserPreferences.lastUserId, 'user1');
    await prefs.set(UserPreferences.liveTvSavedFilterChanges, ['add:group:News']);
    adapter.failResolved = true;
    adapter.acceptedPins = ['group:News'];
    adapter.beforeResponse = (method, path) async {
      if (method == 'POST' && path.contains('/Settings/Profile/')) {
        final saved = prefs.getEffectivePreference(UserPreferences.liveTvSavedFilters);
        platformStore.failCopyKey = 'flutter.${saved.key}';
      }
    };

    expect(await service.pullSettingsForProfile(client, profile: service.syncProfile), isFalse);
    platformStore.failCopyKey = null;
    await prefs.set(UserPreferences.use24HourClock, true);
    await service.pushSettings(client);

    expect(postCount(), 1);
  });

  test('legacy pin adoption tells an open Guide its shortcuts changed', () async {
    final store = PreferenceStore();
    await store.init();
    const pins = UserPreferences.liveTvSavedFilters;
    await store.setStringList(pins.key, ['group:News']);
    await store.setString('pref_last_user_id', 'user1');
    var visible = prefs.get(pins);
    prefs.addListener(() => visible = prefs.get(pins));

    await prefs.adoptLegacyGuidePins();

    expect(visible, ['group:News']);
  });

  test('a failed scoped copy keeps the original shortcut journal on disk', () async {
    final store = PreferenceStore();
    await store.init();
    await prefs.set(UserPreferences.lastUserId, 'user1');
    const queue = UserPreferences.liveTvSavedFilterChanges;
    const pending = ['add:group:News'];
    await store.setStringList(queue.key, pending);
    platformStore.failCopyKey = 'flutter.${prefs.getEffectivePreference(queue).key}';

    final restored = UserPreferences(store);
    await restored.adoptLegacyGuidePins();
    expect(platformStore.refusedCopyWrites, 1);
    await (await SharedPreferences.getInstance()).reload();

    expect(store.getStringList(queue.key), pending);
  });

  test('only the first account to claim a bare shortcut journal can use it', () async {
    final store = PreferenceStore();
    await store.init();
    const queue = UserPreferences.liveTvSavedFilterChanges;
    const pending = ['add:group:News'];
    await store.setStringList(queue.key, pending);
    await prefs.set(UserPreferences.lastUserId, 'user1');
    platformStore.failCopyKey = 'flutter.${prefs.getEffectivePreference(queue).key}';
    when(() => client.userId).thenReturn('user1');
    await service.syncOnLogin(client, serverId: 'srv1');
    expect(store.getStringList(queue.key), pending);

    await prefs.set(UserPreferences.lastUserId, 'user2');
    when(() => client.userId).thenReturn('user2');
    await service.syncOnLogin(client, serverId: 'srv1');
    expect(prefs.get(queue), isEmpty);
    adapter.failDeletes = true;
    expect(await service.resetProfileToDefaults(client, profile: 'global'), isFalse);
    expect(prefs.get(queue), isEmpty);
    expect(store.getStringList(queue.key), pending);
  });

  test('reconnect retries a failed legacy queue copy before replaying pins', () async {
    final store = PreferenceStore();
    await store.init();
    const queue = UserPreferences.liveTvSavedFilterChanges;
    const pending = ['add:group:News'];
    await store.setStringList(queue.key, pending);
    await prefs.set(UserPreferences.lastUserId, 'user1');
    final scoped = prefs.getEffectivePreference(queue).key;
    platformStore.failCopyKey = 'flutter.$scoped';
    when(() => client.userId).thenReturn('user1');
    when(() => client.serverType).thenReturn(ServerType.emby);
    await service.syncOnLogin(client, serverId: 'srv1');
    await (await SharedPreferences.getInstance()).reload();
    expect(store.getStringList(scoped), isNull);
    platformStore.failCopyKey = null;
    adapter.requests.clear();

    await service.retryPendingGuidePins(client, serverId: 'srv1');

    expect(postCount(), 1);
    expect(store.getStringList(scoped), pending);
    expect(store.containsKey(queue.key), isFalse);
  });

  test('reconnect notices legacy pins after the ownership write failed', () async {
    final store = PreferenceStore();
    await store.init();
    const queue = UserPreferences.liveTvSavedFilterChanges;
    const pending = ['add:group:News'];
    await store.setStringList(queue.key, pending);
    await prefs.set(UserPreferences.lastUserId, 'user1');
    platformStore.failCopyKey = 'flutter.live_tv_legacy_guide_pins_owner';
    when(() => client.userId).thenReturn('user1');
    when(() => client.serverType).thenReturn(ServerType.emby);
    await service.syncOnLogin(client, serverId: 'srv1');
    await (await SharedPreferences.getInstance()).reload();
    expect(prefs.get(queue), isEmpty);
    platformStore.failCopyKey = null;
    adapter.requests.clear();

    await service.retryPendingGuidePins(client, serverId: 'srv1');

    expect(postCount(), 1);
    expect(prefs.get(queue), pending);
    expect(store.containsKey(queue.key), isFalse);
  });

  for (final profile in ['global', 'tv']) {
    test('a $profile reset respects pending uploads after a profile switch', () async {
      await service.setSyncProfile(profile);
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      adapter.beforeResponse = (method, path) async {
        if (method != 'DELETE') return;
        deleteStarted.complete();
        await releaseDelete.future;
      };

      final reset = service.resetProfileToDefaults(client, profile: profile);
      await deleteStarted.future;
      await service.setSyncProfile('desktop');
      await prefs.set(UserPreferences.use24HourClock, true);
      await settle();
      releaseDelete.complete();

      expect(await reset, isFalse);
      await settle();
      expect(postCount(), profile == 'global' ? 0 : 1);
    });
  }

  test('a background refresh during reset cannot recreate the device profile', () async {
    final profile = service.syncProfile;
    adapter.resolvedProfile = {'use24HourClock': true};
    await prefs.set(UserPreferences.use24HourClock, true);
    await service.pushSettings(client, force: true);
    adapter.requests.clear();

    final deleteStarted = Completer<void>();
    final releaseDelete = Completer<void>();
    final reloadStarted = Completer<void>();
    final releaseReload = Completer<void>();
    adapter.beforeResponse = (method, path) async {
      if (method == 'DELETE') {
        deleteStarted.complete();
        await releaseDelete.future;
      } else if (path == '/Moonfin/Settings/Resolved/$profile') {
        reloadStarted.complete();
        await releaseReload.future;
      }
    };
    final reset = service.resetProfileToDefaults(client, profile: profile);
    await deleteStarted.future;
    await prefs.set(UserPreferences.lastSonarrCalendarFetchTime, 123456);
    await settle();
    releaseDelete.complete();

    await reloadStarted.future;
    await prefs.set(UserPreferences.lastSonarrCalendarFetchTime, 123457);
    await settle();
    releaseReload.complete();

    expect(await reset, isTrue);
    await settle();
    expect(adapter.requests, contains('GET /Moonfin/Settings/Resolved/$profile'));
    expect(postCount(), 0);
    expect(prefs.get(UserPreferences.use24HourClock), isTrue);
  });

  test('an edit after a reset still reaches the server', () async {
    await service.resetProfileToDefaults(client, profile: 'desktop');

    final posted = adapter.profilePosted = Completer<void>();
    await prefs.set(UserPreferences.use24HourClock, true);
    await posted.future.timeout(const Duration(seconds: 10));

    expect(postCount(), 1);
  });

  for (final (found, remoteClock, editClock, slow) in [
    (false, null, false, true),
    (false, null, true, true),
    (true, false, true, false),
    (true, false, true, true),
    (true, true, true, false),
    (true, null, true, false),
  ]) {
    test('reset merges edits (found: $found, inherited clock: $remoteClock, edit: $editClock, slow: $slow)', () async {
      final profile = service.syncProfile;
      final loading = Completer<void>();
      final release = Completer<void>();
      adapter.failResolved = !found;
      adapter.resolvedProfile = {
        'detailShowFullDate': true,
        'use24HourClock': ?remoteClock,
      };
      adapter.beforeResponse = (method, path) async {
        if (path == '/Moonfin/Settings/Resolved/$profile') {
          loading.complete();
          await release.future;
        }
      };
      final reset = service.resetProfileToDefaults(client, profile: profile);
      await loading.future;
      await prefs.set(UserPreferences.lastSonarrCalendarFetchTime, 123456);
      if (editClock) await prefs.set(UserPreferences.use24HourClock, true);
      if (slow) await settle();
      expect(postCount(), 0);
      release.complete();
      expect(await reset, isTrue);
      await settle();
      final needsUpload = editClock && remoteClock != true;
      expect(postCount(), needsUpload ? 1 : 0);
      if (needsUpload) expect(adapter.postedProfile, {'use24HourClock': true});
      expect(prefs.get(UserPreferences.use24HourClock), editClock || remoteClock == true);
      expect(prefs.get(UserPreferences.detailShowFullDate), found);
    });
  }

  test('the snapshot of the deleted profile stops suppressing', () async {
    // Pushed while everything is still at its default, so the payload the
    // reset leaves behind is the one already recorded. Only clearing the
    // snapshot lets the push below through.
    await service.pushSettingsForProfile(client, profile: 'desktop');
    expect(postCount(), 1);

    adapter.failResolved = true;
    await service.resetProfileToDefaults(client, profile: 'desktop');
    await service.pushSettingsForProfile(client, profile: 'desktop');

    expect(postCount(), 2);
  });

  test('a refused delete leaves the settings alone', () async {
    final posted = adapter.profilePosted = Completer<void>();
    await prefs.set(UserPreferences.use24HourClock, true);
    adapter.failDeletes = true;

    final ok = await service.resetProfileToDefaults(client, profile: 'desktop');

    expect(ok, isFalse);
    expect(prefs.get(UserPreferences.use24HourClock), isTrue);
    await posted.future.timeout(const Duration(seconds: 10));
    expect(postCount(), 1);
  });

  test('a re-ping keeps the incomplete recordings it already has', () async {
    final incomplete = IncompleteRecordingsService(
      client: () => client,
      dio: Dio()..httpClientAdapter = adapter,
    );
    GetIt.instance.registerSingleton<IncompleteRecordingsService>(incomplete);
    int reads() => adapter.requests
        .where((r) => r == 'GET /Moonfin/LiveTv/Recordings/Incomplete')
        .length;

    adapter.incompleteRecordingsSupported = true;
    await service.refreshAvailability(client);
    await pumpEventQueue();
    await service.refreshAvailability(client);
    await pumpEventQueue();

    expect(incomplete.supported, isTrue);
    expect(reads(), 1);

    adapter.incompleteRecordingsSupported = false;
    await service.refreshAvailability(client);

    expect(incomplete.supported, isFalse);
    incomplete.dispose();
  });

  test('signing in takes the notification choices the server keeps', () async {
    final seerrPrefs = GetIt.instance<SeerrPreferences>();
    adapter.notificationPrefs = {
      'notifyOnNewMedia': true,
      'notifyOnIssues': false,
    };

    await service.syncNotificationPrefs(client);

    expect(seerrPrefs.notifyOnNewMedia, isTrue);
    expect(seerrPrefs.notifyOnIssues, isFalse);
    expect(
      adapter.requests,
      isNot(contains('POST /Moonfin/Notifications/Prefs')),
    );
  });

  test('a change the server never got goes up at the next sign-in', () async {
    final seerrPrefs = GetIt.instance<SeerrPreferences>();
    adapter.failNotificationPosts = true;
    await seerrPrefs.setNotifyOnNewMedia(true);
    await service.pushNotificationPrefs(client);
    expect(seerrPrefs.notificationPrefsUnsynced, isTrue);

    adapter.failNotificationPosts = false;
    adapter.notificationPrefs = {'notifyOnNewMedia': false};
    adapter.requests.clear();
    await service.syncNotificationPrefs(client);

    expect(seerrPrefs.notifyOnNewMedia, isTrue);
    expect(seerrPrefs.notificationPrefsUnsynced, isFalse);
    expect(adapter.requests, contains('POST /Moonfin/Notifications/Prefs'));
    expect(
      adapter.requests,
      isNot(contains('GET /Moonfin/Notifications/Prefs')),
    );
  });
}
