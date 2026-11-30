import 'dart:async';

import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/models/live_tv_recording_state.dart';
import 'package:moonfin/data/services/user_data_sync.dart';
import 'package:moonfin/data/viewmodels/live_tv_guide_view_model.dart';
import 'package:moonfin/preference/preference_constants.dart';

import 'package:server_core/server_core.dart';
import 'package:server_emby/server_emby.dart';
import 'package:server_jellyfin/server_jellyfin.dart';

class _MockClient extends Mock implements MediaServerClient {}

class _MockLiveTvApi extends Mock implements LiveTvApi {}

class _GroupedLiveTvApi extends _MockLiveTvApi implements ChannelGroupApi {}

class _MockUserLibraryApi extends Mock implements UserLibraryApi {}

Map<String, dynamic> _channel(String id, {String? number}) => {
  'Id': id,
  'Name': 'Ch $id',
  'ChannelNumber': ?number,
};

Map<String, dynamic> _program(
  String id,
  String channelId, {
  DateTime? start,
  bool isSports = false,
  bool isKids = false,
  bool isPremiere = false,
}) {
  final programStart = start ?? DateTime.parse('2026-09-11T10:00:00Z');
  return {
    'Id': id,
    'ChannelId': channelId,
    'Name': id,
    'StartDate': programStart.toIso8601String(),
    'EndDate': programStart.add(const Duration(minutes: 30)).toIso8601String(),
    'IsSports': isSports,
    'IsKids': isKids,
    'IsPremiere': isPremiere,
  };
}

Map<String, dynamic> _span(
  String id,
  String channelId,
  DateTime start,
  DateTime end,
) => {
  'Id': id,
  'ChannelId': channelId,
  'Name': id,
  'StartDate': start.toIso8601String(),
  'EndDate': end.toIso8601String(),
};

List<String> _requestedIds(Invocation inv) =>
    (inv.namedArguments[#channelIds] as List<String>?) ?? const [];

Future<Map<String, dynamic>> Function(Invocation) _serverFiltered(
  bool Function(String id) isSports,
) =>
    (inv) async => {
      'Items': [
        for (final id in _requestedIds(inv))
          if (isSports(id)) _program('p-$id', id, isSports: true),
      ],
    };

Future<Map<String, dynamic>> _guide(
  LiveTvApi api, {
  GuideFilter? category,
  bool captureChannelIds = false,
  DateTime? start,
  DateTime? end,
}) {
  bool? flag(GuideFilter f, String name) =>
      category == null ? any(named: name) : (category == f ? true : null);
  return api.getGuide(
    startDate: start ?? any(named: 'startDate'),
    endDate: end ?? any(named: 'endDate'),
    channelIds: captureChannelIds
        ? captureAny(named: 'channelIds')
        : any(named: 'channelIds'),
    isMovie: flag(GuideFilter.movies, 'isMovie'),
    isSeries: flag(GuideFilter.series, 'isSeries'),
    isSports: flag(GuideFilter.sports, 'isSports'),
    isNews: flag(GuideFilter.news, 'isNews'),
    isKids: flag(GuideFilter.kids, 'isKids'),
    fields: any(named: 'fields'),
    enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
    enableImages: any(named: 'enableImages'),
    enableUserData: any(named: 'enableUserData'),
    userId: any(named: 'userId'),
  );
}

Future<Map<String, dynamic>> _channelsRequest(LiveTvApi api) => api.getChannels(
  sortBy: any(named: 'sortBy'),
  sortOrder: any(named: 'sortOrder'),
  fields: any(named: 'fields'),
  enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
  userId: any(named: 'userId'),
);

void _stubChannels(LiveTvApi api, List<Map<String, dynamic>> channels) {
  when(() => _channelsRequest(api))
      .thenAnswer((_) async => {'Items': channels});
}

void main() {
  late _MockClient client;
  late _MockLiveTvApi liveTv;

  setUp(() {
    userDataSync.reset();
    client = _MockClient();
    when(() => client.baseUrl).thenReturn('https://guide.test');
    liveTv = _MockLiveTvApi();
    when(() => client.liveTvApi).thenReturn(liveTv);
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    when(() => client.userId).thenReturn('user');
    when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': <dynamic>[]});
  });

  void stubNumberedChannels(int count) =>
      _stubChannels(liveTv, [for (var i = 0; i < count; i++) _channel('c$i', number: '$i')]);

  Completer<Map<String, dynamic>> pendingGuide(GuideFilter filter) {
    final response = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv, category: filter)).thenAnswer((_) => response.future);
    return response;
  }

  Future<LiveTvGuideViewModel> loadFilter(GuideFilter filter, {DateTime? start}) async {
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load(windowStart: start);
    vm.setFilter(filter);
    await pumpEventQueue();
    return vm;
  }

  test('the ordinary lineup ignores rows without a station ID', () async {
    _stubChannels(liveTv, [
      {'Name': 'Missing station ID', 'UserData': {'IsFavorite': true}},
      {..._channel(''), 'UserData': {'IsFavorite': true}},
      {..._channel('news'), 'UserData': {'IsFavorite': true}},
    ]);
    final vm = await loadFilter(GuideFilter.all);

    expect(vm.playbackChannels.single.id, 'news');
    expect(userDataSync.favoriteFor(serverChannelKeyFor(client, 'news')), isTrue);
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['news']]);
  });

  for (final type in [ServerType.emby, ServerType.jellyfin]) {
    test('${type.name} guide accepts good rows and drops malformed optional fields', () async {
      final jellyfin = type == ServerType.jellyfin;
      final groups = jellyfin ? 'groups' : 'Tags';
      final rows = [
        {..._channel('sports', number: '2'), groups: ['Sports'], 'ImageTags': {'Primary': 'logo', 'Thumb': 'thumb'},
          'UserData': {'IsFavorite': true}},
        {..._channel('news'), groups: ['Local'], 'ImageTags': {'Primary': 123, 'Thumb': 'news-thumb'},
          'UserData': [], 'ChannelNumber': 3},
        {..._channel('weather'), groups: [], 'ImageTags': [], 'UserData': {'IsFavorite': 'yes', 'Played': true}},
        if (!jellyfin) {'Id': 'invalid', 'Name': 123},
      ];
      final channelPath = jellyfin ? '/Moonfin/LiveTv/ChannelGroups' : '/LiveTv/Channels';
      final lineupReads = <String>[];
      final transport = InterceptorsWrapper(onRequest: (request, handler) {
        final isLineup = request.path == '/Moonfin/LiveTv/ChannelGroups' ||
            request.path == '/LiveTv/Channels';
        if (isLineup) lineupReads.add(request.path);
        final data = isLineup && jellyfin
            ? {'supported': true, 'channels': rows}
            : {'Items': isLineup ? rows : []};
        handler.resolve(Response(requestOptions: request, statusCode: 200, data: data));
      });
      final dio = Dio(BaseOptions(baseUrl: 'https://guide.test'))..interceptors.add(transport);
      when(() => client.serverType).thenReturn(type);
      when(() => client.liveTvApi).thenReturn(jellyfin
          ? JellyfinMediaServerClient(baseUrl: 'https://guide.test', interceptors: [transport],
              deviceInfo: const DeviceInfo(id: 'test', name: 'Test', appName: 'Moonfin', appVersion: '1')).liveTvApi
          : EmbyLiveTvApi(dio));
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      await vm.load();
      final channels = {for (final c in vm.playbackChannels) c.id: c};
      expect(vm.state, GuideState.ready);
      expect(lineupReads, [channelPath]);
      expect(vm.filters, GuideFilter.values);
      expect(channels.keys, unorderedEquals(['sports', 'news', 'weather']));
      expect(vm.availableGroups, ['Local', 'Sports']);
      expect(channels['sports']!.number, '2');
      expect(channels['sports']!.isFavorite, isTrue);
      expect(channels['sports']!.imageTag, 'logo');
      expect(channels['sports']!.rawData['ImageTags'], {'Primary': 'logo', 'Thumb': 'thumb'});
      expect(channels['news']!.imageTag, isNull);
      expect(channels['news']!.rawData.containsKey('UserData'), isFalse);
      expect(channels['weather']!.imageTag, isNull);
      expect(channels['weather']!.isFavorite, isFalse);
      if (jellyfin) {
        expect(channels['news']!.rawData['ImageTags'], {'Thumb': 'news-thumb'});
        expect(channels['weather']!.rawData['UserData'], {'Played': true});
      } else {
        expect(channels['news']!.number, isNull);
      }
    });
  }

  test('an incomplete Emby lineup keeps the selected group until a complete reply', () async {
    when(() => client.serverType).thenReturn(ServerType.emby);
    final news = {..._channel('news'), 'Tags': ['Local']};
    final sports = {..._channel('sports'), 'Tags': ['Sports']};
    var items = [news, sports];
    final dio = Dio(BaseOptions(baseUrl: 'https://guide.test'))..interceptors.add(
      InterceptorsWrapper(onRequest: (request, handler) {
        handler.resolve(Response(
          requestOptions: request,
          data: {'Items': request.path == '/LiveTv/Channels' ? items : []},
        ));
      }),
    );
    addTearDown(dio.close);
    when(() => client.liveTvApi).thenReturn(EmbyLiveTvApi(dio));
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setGroup('Sports');
    await pumpEventQueue();
    expect(vm.filteredChannels.single.id, 'sports');

    items = [{...news, 'Tags': []}, {...sports, 'Name': 42}];
    await vm.load();
    expect(vm.selectedGroup, 'Sports');
    expect(vm.filteredChannels, isEmpty);
    expect(vm.groupsForChannel('news'), isEmpty);

    items = [news];
    await vm.load();
    expect(vm.selectedGroup, isNull);
    expect(vm.filteredChannels.single.id, 'news');
  });


  test('a search of cached stations keeps a listings denial until a fresh read', () async {
    stubNumberedChannels(51);
    final request = RequestOptions();
    var allowListings = false;
    final requests = <List<String>>[];
    when(() => _guide(liveTv)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      requests.add(ids);
      if (ids.contains('c50') && !allowListings) {
        throw DioException(
          requestOptions: request,
          response: Response(requestOptions: request, statusCode: 401),
        );
      }
      return {
        'Items': [for (final id in ids) _program('show-$id', id)],
      };
    });
    final vm = await loadFilter(GuideFilter.all);
    await vm.loadMorePrograms();
    expect(vm.listingsAccessDenied, isTrue);
    expect(requests, hasLength(2));
    expect(vm.programsForChannel('c12').single.id, 'show-c12');

    vm.setChannelQuery('c12');
    await pumpEventQueue();
    expect(vm.filteredChannels.single.id, 'c12');
    expect(requests, hasLength(2));
    expect(vm.listingsAccessDenied, isTrue);

    allowListings = true;
    vm.setChannelQuery('c50');
    await pumpEventQueue();
    expect(requests, hasLength(3));
    expect(requests.last, ['c50']);
    expect(vm.listingsAccessDenied, isFalse);
    expect(vm.programsForChannel('c50').single.id, 'show-c50');
  });


  test('refining a search with the same denied stations does not fetch again', () async {
    _stubChannels(liveTv, [_channel('news HD'), _channel('sports')]);
    var requests = 0;
    when(() => _guide(liveTv)).thenAnswer((_) async {
      requests++;
      final request = RequestOptions();
      throw DioException(requestOptions: request, response: Response(requestOptions: request, statusCode: 403));
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setChannelQuery('news');
    await pumpEventQueue();
    expect(requests, 2);
    expect(vm.listingsAccessDenied, isTrue);
    vm.setChannelQuery('news HD');
    expect(vm.listingsAccessDenied, isTrue);
    await pumpEventQueue();
    expect(requests, 2);
    vm.setChannelQuery('sports');
    await pumpEventQueue();
    expect(requests, 3);
  });

  group('group membership on guide reload', () {
    late _GroupedLiveTvApi api;
    setUp(() {
      api = _GroupedLiveTvApi();
      when(() => client.liveTvApi).thenReturn(api);
      when(() => client.baseUrl).thenReturn('fixture');
      when(() => _guide(api)).thenAnswer((_) async => {'Items': []});
    });
    test('a superseded lineup read no longer protects the newer favorite cache', () async {
      final staleReply = Completer<ChannelGroupLineup>();
      when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) => staleReply.future);
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      final stale = vm.load();
      await pumpEventQueue();
      final stations = [
        for (var i = 0; i < 2100; i++)
          _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': true},
      ];
      when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => ChannelGroupLineup({}, channels: stations),
      );
      try {
        await vm.load();
        expect(vm.playbackChannels, hasLength(2100));
        final retained = vm.playbackChannels.where((channel) =>
            userDataSync.favoriteFor(serverChannelKeyFor(client, channel.id)) != null);
        expect(retained, hasLength(2000));
        expect(userDataSync.favoriteFor(serverChannelKeyFor(client, 'c0')), isNull);
        expect(userDataSync.favoriteFor(serverChannelKeyFor(client, 'c2099')), isTrue);
      } finally {
        staleReply.complete(const ChannelGroupLineup({}));
        await stale;
      }
    });

    test('a lineup publishes its fresh channel favorite despite pending socket updates', () async {
      final reply = Completer<ChannelGroupLineup>();
      when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) => reply.future);
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      final events = StreamController<ServerWebSocketMessage>(sync: true);
      addTearDown(events.close);
      userDataSync.bindTo(events.stream, serverId: client.baseUrl);
      final key = serverChannelKeyFor(client, 'news');
      userDataSync.publish(key, {'IsFavorite': true});
      final loading = vm.load();
      await pumpEventQueue();
      verify(() => api.getChannelGroups(userId: 'user')).called(1);
      events.add(UserDataChangedMessage(userId: 'user', userDataList: [
        for (var i = 0; i < 2000; i++) {'ItemId': 'episode$i', 'IsFavorite': false},
      ]));
      expect(
        List.generate(2000, (i) => userDataSync.favoriteFor(serverChannelKeyFor(client, 'episode$i'))),
        everyElement(isFalse),
      );

      final observed = <bool?>[];
      void observeFavorite() => observed.add(userDataSync.favoriteFor(key));
      userDataSync.addListener(observeFavorite);
      addTearDown(() => userDataSync.removeListener(observeFavorite));
      reply.complete(ChannelGroupLineup({}, channels: [
        _channel('news')..['UserData'] = {'IsFavorite': false},
      ]));
      await loading;

      expect(vm.playbackChannels.single.isFavorite, isFalse);
      expect(observed, contains(false));
      expect(userDataSync.favoriteFor(key), isFalse);
    });

    test('missing group metadata restores program categories', () async {
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      _stubChannels(api, [_channel('one')]);
      when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({}, programmeCategories: {}),
      );
      await vm.load();
      expect(vm.availableProgrammeCategories, isNot(contains(GuideFilter.sports)));

      when(() => api.getChannelGroups(userId: 'user')).thenThrow(
        TimeoutException('group metadata unavailable'),
      );
      await vm.load();
      expect(vm.availableProgrammeCategories, contains(GuideFilter.sports));
      expect(vm.playbackChannels.single.id, 'one');
    });

    test('the playback group survives a timeout and partial membership until confirmed', () async {
      _stubChannels(api, [_channel('fox'), _channel('news')]);
      final vm = LiveTvGuideViewModel(client, initialFilter: (GuideFilter.all, 'Sports'));
      addTearDown(vm.dispose);

      when(() => api.getChannelGroups(userId: 'user')).thenThrow(TimeoutException('timed out'));
      await vm.load();
      expect(vm.selectedGroup, 'Sports');
      expect(vm.availableGroups, contains('Sports'));
      expect(vm.filteredChannels, isEmpty);

      const news = {'news': {'News'}};
      var lineup = const ChannelGroupLineup(news, partial: true, unresolvedChannelIds: {'fox'});
      when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async => lineup);
      await vm.load();
      expect(vm.selectedGroup, 'Sports');
      expect(vm.filteredChannels, isEmpty);
      lineup = const ChannelGroupLineup({...news, 'fox': {'Sports'}});
      await vm.load();
      expect(vm.filteredChannels.map((channel) => channel.id), ['fox']);
      lineup = const ChannelGroupLineup(news);
      await vm.load();
      expect(vm.selectedGroup, isNull);
      expect(vm.filteredChannels.map((channel) => channel.id), unorderedEquals(['fox', 'news']));
    });
  });

  test('channel groups page by channel and keep every programme', () async {
    final grouped = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(grouped);
    when(() => client.baseUrl).thenReturn('fixture');
    final channels = [
      for (var i = 0; i < 200; i++) _channel('c$i', number: '$i'),
    ];
    _stubChannels(grouped, channels);
    when(() => grouped.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => ChannelGroupLineup({
        for (var i = 100; i < 162; i++) 'c$i': {'US| SPORTS', 'Kids'},
        'invisible': {'private group'},
      }),
    );
    final pages = <List<String>>[];
    when(() => _guide(grouped)).thenAnswer((inv) async {
      final ids = _requestedIds(inv);
      pages.add(ids);
      return {
        'Items': [
          for (final id in ids) ...[
            _program('news-$id', id),
            _program('sport-$id', id, isSports: true),
          ],
        ],
      };
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    expect(vm.availableGroups, ['Kids', 'US| SPORTS']);
    vm.setGroup('US| SPORTS');
    await Future<void>.delayed(Duration.zero);
    expect(
      vm.filteredChannels.map((c) => c.id),
      channels.skip(100).take(62).map((c) => c['Id']),
    );
    expect(vm.programsForChannel('c100').map((p) => p.name), [
      'news-c100',
      'sport-c100',
    ]);
    expect(vm.programsHighWater, 50);
    await vm.loadMorePrograms();
    expect(vm.hasMorePrograms, false);
    expect(pages.map((p) => p.length), [50, 50, 12]);
    expect(pages.last.first, 'c150');
    verify(() => _guide(grouped, category: GuideFilter.all)).called(pages.length);
    for (final channel in vm.filteredChannels) {
      expect(vm.programsForChannel(channel.id).map((p) => p.name),
          ['news-${channel.id}', 'sport-${channel.id}']);
    }
  });
  test('load() fetches only the first batch; loadMorePrograms() paginates the rest', () async {
    // 120 channels → batches of 50 (never one giant all-channels request).
    final channels = List.generate(120, (i) => _channel('c$i'));
    _stubChannels(liveTv, channels);

    final vm = LiveTvGuideViewModel(client);
    await vm.load();

    // Initial load requested exactly one batch of 50 channels, not all 120.
    final captured = verify(() => _guide(liveTv, captureChannelIds: true)).captured;
    expect(captured.length, 1);
    expect((captured.single as List).length, 50);
    expect(vm.programsHighWater, 50);
    expect(vm.hasMorePrograms, isTrue);

    await vm.loadMorePrograms();
    expect(vm.programsHighWater, 100);
    expect(vm.hasMorePrograms, isTrue);

    await vm.loadMorePrograms();
    expect(vm.programsHighWater, 120);
    expect(vm.hasMorePrograms, isFalse);

    // Further calls are no-ops once every channel has been requested.
    await vm.loadMorePrograms();
    expect(vm.programsHighWater, 120);
  });

  test('a stale response for a superseded window is discarded', () async {
    final vm = LiveTvGuideViewModel(client);
    final early = DateTime(2026, 9, 9, 20);
    final later = early.add(const Duration(hours: 3));
    _stubChannels(liveTv, List.generate(51, (i) => _channel('c$i')));
    await vm.load(windowStart: early);
    await vm.loadMorePrograms();
    clearInteractions(liveTv);

    final oldBatch = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((_) => oldBatch.future);
    final superseded = vm.recordingChanged();
    await pumpEventQueue();
    final oldRequests =
        verify(() => _guide(liveTv, captureChannelIds: true)).captured;
    expect(oldRequests, hasLength(1));
    expect(oldRequests.single as List<String>, containsAll(['c0', 'c49']));
    when(() => _guide(liveTv)).thenAnswer((inv) async => {
      'Items': [if (_requestedIds(inv).contains('c1')) _program('current', 'c1', start: later)],
    });
    expect(await vm.setWindowStart(later, paging: true), isTrue);
    clearInteractions(liveTv);
    // The first window's reply lands last and must not overwrite the second.
    oldBatch.complete({
      'Items': [_program('stale', 'c1', start: early)],
    });
    await superseded;
    verifyNever(() => _guide(liveTv));

    expect(vm.windowStart, later);
    expect(vm.programsForChannel('c1').single.id, 'current');
  });

  test('paging during an outage keeps the old window until at least one batch recovers', () async {
    stubNumberedChannels(120);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    final start = DateTime.utc(2026, 9, 11, 10);
    final visited = <String>{};
    when(() => _guide(liveTv)).thenAnswer((inv) async {
      final ids = _requestedIds(inv);
      visited.addAll(ids);
      return {
        'Items': [
          if (ids.contains('c0')) _program('old', 'c0', start: start),
          if (ids.contains('c100')) _program('old-last-page', 'c100', start: start),
        ],
        if (ids.contains('c50')) 'FailedChannelIds': ids,
      };
    });
    await vm.load(windowStart: start);
    while (vm.hasMorePrograms) {
      final count = visited.length;
      await vm.loadMorePrograms();
      expect(visited.length, greaterThan(count));
      expect(visited.length, lessThanOrEqualTo(120));
    }
    expect(visited, {for (var i = 0; i < 120; i++) 'c$i'});
    expect(vm.loadStateFor('c50'), GuideChannelLoadState.failed);
    expect(vm.programsForChannel('c100').single.id, 'old-last-page');
    final next = vm.windowEnd;
    var offline = true;
    when(() => _guide(liveTv)).thenAnswer((inv) async {
      final ids = _requestedIds(inv);
      if (offline || ids.contains('c50')) throw TimeoutException('tuner offline');
      return {'Items': [for (final id in ids) _program('next-$id', id, start: next)]};
    });
    final revision = vm.failedWindowMoveRevision;
    expect(await vm.setWindowStart(next), isFalse);
    expect(vm.windowStart, start);
    expect(vm.failedWindowMoveRevision, revision + 1);
    expect(vm.programsForChannel('c0').single.id, 'old');
    offline = false;
    expect(await vm.setWindowStart(next), isTrue);
    expect(vm.windowStart, next);
    expect(vm.programsForChannel('c0').single.id, 'next-c0');
    expect(vm.hasProgramsFor('c50'), isFalse);
    expect(vm.programsForChannel('c100').single.id, 'next-c100');
  });

  test('a stale lazy batch cannot merge into a reloaded window', () async {
    _stubChannels(liveTv, [_channel('c1')]);
    final pending = <Completer<Map<String, dynamic>>>[];
    when(() => _guide(liveTv, category: GuideFilter.all)).thenAnswer((_) {
      final completer = Completer<Map<String, dynamic>>();
      pending.add(completer);
      return completer.future;
    });

    final vm = LiveTvGuideViewModel(client);
    final early = DateTime(2026, 9, 9, 20);
    final later = early.add(const Duration(hours: 3));
    final superseded = vm.load(windowStart: early);
    await pumpEventQueue();
    final current = vm.load(windowStart: later);
    await pumpEventQueue();

    expect(pending, hasLength(2));
    pending[1].complete({
      'Items': [_program('current', 'c1', start: later)],
    });
    await current;
    pending[0].complete({
      'Items': [_program('stale', 'c1', start: early)],
    });
    await superseded;

    expect(vm.programsForChannel('c1').map((p) => p.id), ['current']);
    expect(vm.programsHighWater, 1);
  });

  test('targeted replacement leaves unrelated channels untouched', () async {
    _stubChannels(liveTv, [_channel('c0'), _channel('c1')]);

    final start = DateTime(2026, 9, 9, 20);
    void stubGuide(String prefix) {
      when(() => _guide(liveTv, category: GuideFilter.all)).thenAnswer((invocation) async {
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        return {
          'Items': [
            for (final id in ids) _program('$prefix-$id', id, start: start),
          ],
        };
      });
    }

    stubGuide('old');
    final vm = LiveTvGuideViewModel(client);
    await vm.load();
    expect(vm.programsForChannel('c0').single.id, 'old-c0');

    stubGuide('new');
    await vm.replacePrograms(
      channelIds: const ['c1'],
      from: start,
      to: start.add(const Duration(hours: 3)),
    );

    expect(vm.programsForChannel('c0').single.id, 'old-c0');
    expect(vm.programsForChannel('c1').single.id, 'new-c1');
    expect(vm.state, GuideState.ready);
  });

  test('a targeted initial load requests only the named channels', () async {
    final channels = List.generate(120, (i) => _channel('c$i'));
    _stubChannels(liveTv, channels);

    final vm = LiveTvGuideViewModel(client);
    await vm.load(initialChannelIds: const ['c7', 'c9']);

    final captured = verify(() => _guide(liveTv, captureChannelIds: true)).captured;
    expect(captured.length, 1);
    expect(captured.single, ['c7', 'c9']);
    // The ordered scroll prefix is untouched by a targeted open.
    expect(vm.programsHighWater, 0);
  });

  test(
    'moving the window replaces loaded rows without a loading state',
    () async {
      _stubChannels(liveTv, [_channel('c0')]);

      final firstStart = DateTime(2026, 9, 9, 20);
      final secondStart = firstStart.add(const Duration(minutes: 30));
      final replacement = Completer<Map<String, dynamic>>();
      var call = 0;
      when(() => _guide(liveTv, category: GuideFilter.all)).thenAnswer((_) {
        call++;
        if (call == 1) {
          return Future.value({
            'Items': [_program('old', 'c0', start: firstStart)],
          });
        }
        return replacement.future;
      });

      final vm = LiveTvGuideViewModel(client);
      await vm.load(windowStart: firstStart);
      final moving = vm.setWindowStart(secondStart);
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(vm.windowStart, firstStart);
      expect(vm.programsForChannel('c0').single.id, 'old');

      replacement.complete({
        'Items': [_program('new', 'c0', start: secondStart)],
      });
      expect(await moving, isTrue);
      expect(vm.windowStart, secondStart);
      expect(vm.programsForChannel('c0').single.id, 'new');

      when(() => _guide(liveTv)).thenThrow(Exception('offline'));
      await expectLater(vm.setWindowStart(firstStart), throwsException);
      expect(vm.windowStart, secondStart);
      expect(vm.programsForChannel('c0').single.id, 'new');
    },
  );

  test('leaving the guide stops carousel refresh requests', () async {
    stubNumberedChannels(1);
    final vm = LiveTvGuideViewModel(client);
    await vm.load();
    vm.dispose();
    clearInteractions(liveTv);
    await vm.refreshCarouselPrograms();
    verifyNever(() => _guide(liveTv));
  });

  group('program-end boundary refresh', () {
    final base = DateTime(2026, 9, 11, 12);
    late DateTime clock;
    late LiveTvGuideViewModel vm;
    late List<Map<String, dynamic>> items;
    late List<DateTime> requestedFrom;
    late List<DateTime> requestedTo;
    late List<List<String>> requestedChannelIds;
    late bool guideThrows;

    DateTime at(int minutes) => base.add(Duration(minutes: minutes));

    setUp(() {
      clock = base;
      vm = LiveTvGuideViewModel(client, now: () => clock);
      guideThrows = false;
      items = <Map<String, dynamic>>[];
      requestedFrom = <DateTime>[];
      requestedTo = <DateTime>[];
      requestedChannelIds = <List<String>>[];

      _stubChannels(liveTv, [_channel('c0')]);

      when(() => _guide(liveTv, category: GuideFilter.all)).thenAnswer((invocation) async {
        requestedFrom.add(invocation.namedArguments[#startDate] as DateTime);
        requestedTo.add(invocation.namedArguments[#endDate] as DateTime);
        requestedChannelIds.add(_requestedIds(invocation));
        if (guideThrows) throw StateError('guide unavailable');
        return {'Items': List<Map<String, dynamic>>.from(items)};
      });
    });

    tearDown(() => vm.dispose());

    // A retained ended program plus one airing program. The schedule stops at
    // at(30), so a refresh past that boundary genuinely needs extending.
    void seedLapsingSchedule() {
      items = [
        _span('ended', 'c0', at(-90), at(-60)),
        _span('airing', 'c0', at(-60), at(30)),
      ];
    }

    test('an ended showing stays in the guide while a missing next listing gets a delayed retry', () async {
      seedLapsingSchedule();
      await vm.load();
      vm.scheduleBoundaryRefresh();
      expect(vm.boundaryDueAt, at(30));
      clock = at(31);
      await vm.handleBoundaryElapsed();
      await pumpEventQueue();
      expect(requestedFrom, hasLength(2));
      expect(vm.programsForChannel('c0').map((p) => p.id), ['ended', 'airing']);
      expect(vm.nextBoundaryAt, isNull);
      expect(vm.boundaryDueAt, clock.add(LiveTvGuideViewModel.noNewCoverageRetry));
    });

    test('a superseded boundary denial backs off while a time move is pending', () async {
      seedLapsingSchedule();
      await vm.load();
      vm.scheduleBoundaryRefresh();
      final start = vm.windowStart;
      final next = vm.windowEnd;
      final target = Completer<Map<String, dynamic>>();
      var attempts = 0;
      final request = RequestOptions();
      when(() => _guide(liveTv, category: GuideFilter.all, start: start)).thenAnswer((_) async {
        if (++attempts == 1) {
          throw DioException(
            requestOptions: request,
            response: Response(requestOptions: request, statusCode: 403),
          );
        }
        return {'Items': items};
      });
      when(() => _guide(liveTv, category: GuideFilter.all, start: next))
          .thenAnswer((_) => target.future);

      final move = vm.setWindowStart(next);
      await pumpEventQueue();
      verify(() => _guide(liveTv, category: GuideFilter.all, start: next)).called(1);
      clock = at(31);
      await vm.handleBoundaryElapsed();
      await pumpEventQueue();
      final due = vm.boundaryDueAt;
      final boundaryAttempts = attempts;
      expect(vm.listingsAccessDenied, isFalse);
      target.complete({'Items': [_span('new-window', 'c0', next, next.add(vm.guideWindow))]});
      expect(await move, isTrue);

      expect(boundaryAttempts, 1);
      expect(due, clock.add(LiveTvGuideViewModel.failureBackoff));
      expect(vm.listingsAccessDenied, isFalse);
    });

    test('a stale boundary denial after favorite reordering keeps the timer active', () async {
      _stubChannels(liveTv, [_channel('c0'), _channel('c1')]);
      vm.setSortBy(ChannelSortBy.favoritesFirst);
      seedLapsingSchedule();
      await vm.load();
      vm.scheduleBoundaryRefresh();
      clock = at(31);
      final reply = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv, category: GuideFilter.all)).thenAnswer((_) => reply.future);
      clearInteractions(liveTv);
      final boundary = vm.handleBoundaryElapsed();
      await pumpEventQueue();
      verify(() => _guide(liveTv, category: GuideFilter.all)).called(1);
      final key = channelFavoriteKey(vm.channelForId('c1')!.rawData)!;
      userDataSync.publish(key, {'IsFavorite': true});
      vm.syncChannelUserData();
      expect(vm.filteredChannels.first.id, 'c1');

      final request = RequestOptions();
      reply.completeError(DioException(
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 403),
      ));
      await boundary;
      expect(vm.listingsAccessDenied, isFalse);
      expect(vm.boundaryDueAt, clock.add(LiveTvGuideViewModel.failureBackoff));
    });

    test('a superseded boundary read lets the newer replacement finish', () async {
      seedLapsingSchedule();
      await vm.load();
      vm.scheduleBoundaryRefresh();
      clock = at(31);
      final older = Completer<Map<String, dynamic>>();
      final newer = Completer<Map<String, dynamic>>();
      var reads = 0;
      when(() => _guide(liveTv, category: GuideFilter.all)).thenAnswer((_) async {
        switch (++reads) {
          case 1: return older.future;
          case 2: return newer.future;
          default: return {'Items': items};
        }
      });
      final boundary = vm.handleBoundaryElapsed();
      await pumpEventQueue();
      expect(reads, 1);
      final replacement = vm.replacePrograms(channelIds: ['c0'], from: at(30), to: at(60));
      await pumpEventQueue();
      expect(reads, 2);
      older.complete({'Items': items});
      await boundary;
      await pumpEventQueue();
      final readsBeforeReplacement = reads;
      newer.complete({'Items': [_span('newer', 'c0', at(30), at(60))]});
      final replaced = await replacement;
      expect(readsBeforeReplacement, 2);
      expect(replaced, isTrue);
      expect(vm.programsForChannel('c0').single.id, 'newer');
    });

    test('a cached future start promotes while browsing ahead', () async {
      items = [_span('upcoming', 'c0', at(30), at(60))];
      await vm.load(windowStart: at(15), livePosition: false);
      vm.scheduleBoundaryRefresh();
      expect(vm.boundaryDueAt, at(30));
      String? lastNotifiedProgram;
      vm.addListener(() => lastNotifiedProgram = vm.nowNextForChannel('c0').now?.id);
      clock = at(31);
      await vm.handleBoundaryElapsed();
      expect(lastNotifiedProgram, 'upcoming');
      expect(requestedFrom, hasLength(1));
      expect(vm.boundaryDueAt, at(60));
    });

    test('a cached next program promotes with no request', () async {
      items = [
        _span('ended', 'c0', at(-90), at(-60)),
        _span('airing', 'c0', at(-60), at(30)),
        _span('next', 'c0', at(30), at(90)),
      ];

      await vm.load();
      vm.scheduleBoundaryRefresh();
      expect(requestedFrom, hasLength(1));

      String? lastNotifiedProgram;
      vm.addListener(() => lastNotifiedProgram = vm.nowNextForChannel('c0').now?.id);
      clock = at(31);
      await vm.handleBoundaryElapsed();

      expect(lastNotifiedProgram, 'next');
      expect(requestedFrom, hasLength(1));
      expect(vm.boundaryDueAt, at(90));
    });

    test(
      'boundary refresh preserves the viewport and covers live horizon',
      () async {
        seedLapsingSchedule();

        await vm.load(windowStart: at(-360));
        vm.scheduleBoundaryRefresh();

        clock = at(31);
        items = [...items, _span('next', 'c0', at(30), at(200))];
        await vm.handleBoundaryElapsed();

        expect(requestedFrom.last, vm.windowStart);
        expect(
          requestedTo.last,
          at(31).add(LiveTvGuideViewModel.rollingRefreshHorizon),
        );
        expect(vm.boundaryDueAt, at(200));
      },
    );

    test(
      'rolling refresh reanchors beyond cached coverage in one bounded window',
      () async {
        _stubChannels(liveTv, [_channel('c0'), _channel('c1')]);
        items = [
          _span('old-0', 'c0', at(-60), at(30)),
          _span('old-1', 'c1', at(-60), at(30)),
        ];

        await vm.load();

        // The cache ends before the current clock. Staleness is coverage-based.
        clock = at(45);
        items = [
          _span('new-0', 'c0', at(35), at(90)),
          _span('new-1', 'c1', at(35), at(90)),
        ];
        await vm.refreshCarouselPrograms();

        expect(requestedFrom, hasLength(2));
        expect(requestedChannelIds.last, containsAll(<String>['c0', 'c1']));
        expect(
          requestedFrom.last,
          at(45).subtract(LiveTvGuideViewModel.rollingRefreshLookback),
        );
        expect(
          requestedTo.last,
          at(45).add(LiveTvGuideViewModel.rollingRefreshHorizon),
        );
        expect(vm.programsForChannel('c0').single.id, 'new-0');
        expect(vm.programsForChannel('c1').single.id, 'new-1');
      },
    );

    test('overlapping rolling refresh calls share one request', () async {
      seedLapsingSchedule();
      await vm.load();

      final reply = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv)).thenAnswer((_) => reply.future);

      final first = vm.refreshCarouselPrograms();
      await pumpEventQueue();
      final second = vm.refreshCarouselPrograms();

      expect(second, same(first));
      verify(() => _guide(liveTv)).called(2);
      reply.complete({
        'Items': [_span('new', 'c0', at(-10), at(90))],
      });
      await Future.wait([first, second]);

      expect(vm.programsForChannel('c0').single.id, 'new');
    });

    test('a superseding replacement rejects a stale rolling reply', () async {
      seedLapsingSchedule();
      await vm.load();

      final pending = <Completer<Map<String, dynamic>>>[];
      when(() => _guide(liveTv)).thenAnswer((_) {
        final reply = Completer<Map<String, dynamic>>();
        pending.add(reply);
        return reply.future;
      });

      vm.scheduleBoundaryRefresh();
      final rolling = vm.refreshCarouselPrograms();
      await pumpEventQueue();
      final replacement = vm.replacePrograms(
        channelIds: const ['c0'],
        from: at(0),
        to: at(90),
      );
      await pumpEventQueue();

      expect(pending, hasLength(2));
      pending[1].complete({
        'Items': [_span('current', 'c0', at(-10), at(90))],
      });
      await replacement;
      pending[0].complete({
        'Items': [_span('stale', 'c0', at(-10), at(60))],
      });
      await rolling;

      expect(vm.programsForChannel('c0').single.id, 'current');
      expect(vm.boundaryDueAt, at(90));
    });

    for (final denied in [false, true]) {
      test('a stale carousel ${denied ? 'denial' : 'reply'} backs off while a newer read finishes', () async {
        seedLapsingSchedule();
        await vm.load();
        vm.scheduleBoundaryRefresh();
        clock = at(31);
        final older = Completer<Map<String, dynamic>>();
        final newer = Completer<Map<String, dynamic>>();
        var reads = 0;
        when(() => _guide(liveTv)).thenAnswer((_) async {
          switch (++reads) {
            case 1: return older.future;
            case 2: return newer.future;
            default: return {'Items': items};
          }
        });
        final rolling = vm.refreshCarouselPrograms();
        await pumpEventQueue();
        final replacement = vm.replacePrograms(channelIds: ['c0'], from: at(30), to: at(60));
        await pumpEventQueue();
        expect(reads, 2);

        if (denied) {
          final request = RequestOptions();
          older.completeError(DioException(
            requestOptions: request,
            response: Response(requestOptions: request, statusCode: 403),
          ));
        } else {
          older.complete({'Items': items});
        }
        await rolling;
        await pumpEventQueue();
        final readsBeforeReplacement = reads;
        final due = vm.boundaryDueAt;
        expect(vm.listingsAccessDenied, isFalse);
        newer.complete({'Items': [_span('newer', 'c0', at(30), at(60))]});
        final replaced = await replacement;

        expect(readsBeforeReplacement, 2);
        expect(due, clock.add(LiveTvGuideViewModel.failureBackoff));
        expect(vm.listingsAccessDenied, isFalse);
        expect(replaced, isTrue);
        expect(vm.programsForChannel('c0').single.id, 'newer');
      });
    }

    test('a failed rolling refresh preserves the existing cache', () async {
      seedLapsingSchedule();
      await vm.load();

      guideThrows = true;
      await vm.refreshCarouselPrograms();

      expect(vm.programsForChannel('c0').map((p) => p.id), ['ended', 'airing']);
      expect(vm.boundaryDueAt, clock.add(LiveTvGuideViewModel.failureBackoff));
    });

    test('an overnight carousel retry uses the rolling range for the failed station', () async {
      _stubChannels(liveTv, [_channel('c0'), _channel('c1')]);
      await vm.load(windowStart: base);
      clock = at(720);
      when(() => _guide(liveTv, category: GuideFilter.all)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        requestedChannelIds.add(ids);
        requestedFrom.add(inv.namedArguments[#startDate] as DateTime);
        requestedTo.add(inv.namedArguments[#endDate] as DateTime);
        final retry = !ids.contains('c0');
        return {
          'Items': [for (final id in ids) _span(retry ? 'recovered-$id' : id, id, at(720), at(810))],
          if (!retry) 'FailedChannelIds': ['c1'],
        };
      });
      await vm.refreshCarouselPrograms();
      expect(requestedChannelIds.last, ['c0', 'c1']);
      clock = vm.boundaryDueAt!;
      await vm.handleBoundaryElapsed();

      expect(requestedChannelIds.last, ['c1']);
      expect(requestedFrom.last, clock.subtract(LiveTvGuideViewModel.rollingRefreshLookback));
      expect(requestedTo.last, clock.add(LiveTvGuideViewModel.rollingRefreshHorizon));
      expect(vm.programsForChannel('c1').single.id, 'recovered-c1');
      expect(vm.loadStateFor('c1'), GuideChannelLoadState.loaded);
    });

    test('scheduled retry fetches a channel that never loaded', () async {
      _stubChannels(liveTv, [_channel('healthy'), _channel('missing')]);
      when(() => _guide(liveTv)).thenAnswer((_) async => {
        'Items': [_span('airing', 'healthy', at(0), at(30))],
        'FailedChannelIds': ['missing'],
      });

      await vm.load();
      vm.scheduleBoundaryRefresh();
      await vm.recordingChanged();
      expect(vm.loadStateFor('missing'), GuideChannelLoadState.failed);
      expect(vm.boundaryDueAt, clock.add(LiveTvGuideViewModel.failureBackoff));

      when(() => _guide(liveTv)).thenAnswer((inv) async {
        requestedChannelIds.add(_requestedIds(inv));
        return {'Items': [_span('recovered', 'missing', at(0), at(30))]};
      });
      clock = vm.boundaryDueAt!;
      await vm.handleBoundaryElapsed();

      expect(requestedChannelIds, [['missing']]);
      expect(vm.programsForChannel('missing').single.id, 'recovered');
      expect(vm.loadStateFor('missing'), GuideChannelLoadState.loaded);
      expect(vm.programsForChannel('healthy').single.id, 'airing');
    });

    test('the quarter-hour refresh checks an empty station while another station keeps failing', () async {
      stubNumberedChannels(2);
      items.add(_span('airing', 'c0', at(0), at(45)));
      await vm.load(windowStart: at(0));
      vm.scheduleBoundaryRefresh();
      expect(vm.loadStateFor('c1'), GuideChannelLoadState.loaded);
      expect(vm.programsForChannel('c1'), isEmpty);
      when(() => _guide(liveTv, category: GuideFilter.all)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        requestedChannelIds.add(ids);
        return {
          'Items': [
            if (ids.contains('c1') && !clock.isBefore(at(15)))
              _span('new listing', 'c1', at(15), at(45)),
          ],
          'FailedChannelIds': ['c0'],
        };
      });
      await vm.recordingChanged();
      requestedChannelIds.clear();
      clock = vm.boundaryDueAt!;
      await vm.handleBoundaryElapsed();
      expect(requestedChannelIds, [['c0']]);
      expect(vm.boundaryDueAt, isNotNull);

      clock = at(15);
      await vm.refreshAtQuarterHour();
      expect(requestedChannelIds, [['c0'], ['c0', 'c1']]);
      expect(vm.programsForChannel('c1').single.id, 'new listing');
      expect(vm.programsForChannel('c0').single.id, 'airing');
    });

    test('a failed refresh backs off and keeps the data', () async {
      seedLapsingSchedule();
      await vm.load();
      vm.scheduleBoundaryRefresh();

      clock = at(31);
      guideThrows = true;
      await vm.handleBoundaryElapsed();

      expect(vm.programsForChannel('c0').map((p) => p.id), ['ended', 'airing']);
      expect(vm.boundaryDueAt, at(31).add(LiveTvGuideViewModel.failureBackoff));
    });

    test('a failed replacement outside the loaded page gets a scheduled retry', () async {
      _stubChannels(liveTv, [_channel('healthy'), _channel('missing')]);
      await vm.load(initialChannelIds: ['healthy']);
      vm.scheduleBoundaryRefresh();
      when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': [], 'FailedChannelIds': ['missing']});
      expect(await vm.replacePrograms(channelIds: ['missing'], from: at(0), to: at(90)), isFalse);
      clock = vm.boundaryDueAt!;
      final retry = <List<String>>[];
      when(() => _guide(liveTv)).thenAnswer((inv) async {
        retry.add(_requestedIds(inv));
        return {'Items': [_span('recovered', 'missing', at(0), at(30))]};
      });
      await vm.handleBoundaryElapsed();
      expect(retry, [['missing']]);
      expect(vm.programsForChannel('missing').single.id, 'recovered');
    });

    testWidgets('a retry that expires during a superseded refresh still recovers listings', (tester) async {
      seedLapsingSchedule();
      await vm.load();
      vm.scheduleBoundaryRefresh();
      clock = at(31);
      final pending = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv)).thenAnswer((_) => pending.future);
      clearInteractions(liveTv);
      final stale = vm.handleBoundaryElapsed();
      await tester.pump();
      verify(() => _guide(liveTv)).called(1);

      when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': [], 'FailedChannelIds': ['c0']});
      expect(await vm.replacePrograms(channelIds: ['c0'], from: at(0), to: at(90)), isFalse);
      const backoff = LiveTvGuideViewModel.failureBackoff;
      expect(vm.boundaryDueAt, clock.add(backoff));
      clock = clock.add(backoff);
      await tester.pump(backoff);
      expect(vm.boundaryDueAt, isNull);
      pending.complete({'Items': []});
      await stale;

      when(() => _guide(liveTv)).thenAnswer((_) async => {
        'Items': [_span('recovered', 'c0', at(30), at(90))],
      });
      clock = clock.add(backoff);
      await tester.pump(backoff);
      vm.cancelBoundaryRefresh();
      expect(vm.programsForChannel('c0').single.id, 'recovered');
    });

    test('a canceled boundary refresh cannot rearm after its response', () async {
      seedLapsingSchedule();
      await vm.load();
      vm.scheduleBoundaryRefresh();
      clock = at(31);
      final reply = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv)).thenAnswer((_) => reply.future);
      clearInteractions(liveTv);
      final refresh = vm.handleBoundaryElapsed();
      await pumpEventQueue();
      verify(() => _guide(liveTv)).called(1);
      vm.cancelBoundaryRefresh();
      reply.complete({'Items': [_span('later', 'c0', at(30), at(90))]});
      await refresh;
      expect(vm.boundaryDueAt, isNull);
    });

    test('a boundary passed while suspended refreshes on resume', () async {
      seedLapsingSchedule();
      await vm.load();
      vm.scheduleBoundaryRefresh();

      // The timer couldn't fire while the app was suspended.
      clock = at(45);
      vm.scheduleBoundaryRefresh();
      await pumpEventQueue();

      expect(requestedFrom, hasLength(2));
    });

    test('an empty schedule arms no timer', () async {
      items = <Map<String, dynamic>>[];

      await vm.load();
      vm.scheduleBoundaryRefresh();

      expect(vm.boundaryDueAt, isNull);
      expect(requestedFrom, hasLength(1));
    });

    test('an all-expired schedule refreshes immediately once', () async {
      items = [_span('expired', 'c0', at(-90), at(-30))];

      await vm.load();

      vm.scheduleBoundaryRefresh();
      await pumpEventQueue();

      expect(requestedFrom, hasLength(2));
      expect(
        vm.boundaryDueAt,
        clock.add(LiveTvGuideViewModel.noNewCoverageRetry),
      );
    });
  });

  group('re-entry and exit', () {
    setUp(() {
      _stubChannels(liveTv, [_channel('c0')]);
    });

    test(
      're-entry with a window over 30 minutes stale forces a reload',
      () async {
        var clock = DateTime(2026, 9, 9, 20);
        final vm = LiveTvGuideViewModel(client, now: () => clock);
        await vm.load();
        clearInteractions(liveTv);

        clock = clock.add(const Duration(minutes: 31));
        await vm.reloadIfStale();

        verify(() => _guide(liveTv, category: GuideFilter.all)).called(1);
        // A forced reload recomputes the window from the current clock.
        expect(vm.windowStart, DateTime(2026, 9, 9, 20));
      },
    );

    test('re-entry within 30 minutes does not reload', () async {
      var clock = DateTime(2026, 9, 9, 20);
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();
      clearInteractions(liveTv);

      clock = clock.add(const Duration(minutes: 29));
      await vm.reloadIfStale();

      verifyZeroInteractions(liveTv);
    });

    test('exiting a paged-ahead session resets the window to now', () async {
      var clock = DateTime(2026, 9, 9, 20);
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();

      await vm.shiftWindow(const Duration(hours: 6));
      expect(vm.windowStart, DateTime(2026, 9, 9, 26));

      clock = clock.add(const Duration(hours: 2));
      vm.resetWindowOnExit();

      expect(vm.windowStart, DateTime(2026, 9, 9, 22));
      expect(vm.windowEnd, DateTime(2026, 9, 10, 0, 30));
      expect(vm.guideDate, clock);
    });

    test('a reset window is reloaded on the next entry', () async {
      var clock = DateTime(2026, 9, 9, 20);
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();
      await vm.shiftWindow(const Duration(hours: 3));

      final liveStart = DateTime(2026, 9, 9, 21, 45);
      clock = DateTime(2026, 9, 9, 22);
      vm.resetWindowOnExit(windowStart: liveStart);
      clearInteractions(liveTv);

      await vm.reloadIfStale(windowStart: liveStart);

      verify(() => _guide(liveTv, category: GuideFilter.all, start: liveStart)).called(1);
    });
  });

  group('recording defaults carry the program id', () {
    setUp(() {
      _stubChannels(liveTv, [_channel('c0')]);
      when(() => liveTv.createTimer(any())).thenAnswer((_) async {});
    });

    test(
      'toggleProgramRecording creates a timer for the program\'s own id',
      () async {
        final vm = LiveTvGuideViewModel(client);
        await vm.load();

        final program = GuideProgram(
          id: 'program-42',
          channelId: 'c0',
          name: 'Test',
          startDate: DateTime(2026, 9, 9, 20),
          endDate: DateTime(2026, 9, 9, 21),
          rawData: const {},
        );
        await vm.toggleProgramRecording(program);

        verify(() => liveTv.createTimer('program-42')).called(1);
      },
    );
  });

  test(
    'favoriting re-sorts only when the sort reads the favorite flag',
    () async {
      final channels = [
        {'Id': 'c1', 'Name': 'Ch 1', 'ChannelNumber': '1'},
        {'Id': 'c2', 'Name': 'Ch 2', 'ChannelNumber': '2'},
        {'Id': 'c3', 'Name': 'Ch 3', 'ChannelNumber': '3'},
      ];
      _stubChannels(liveTv, channels);
      final userLibrary = _MockUserLibraryApi();
      when(() => client.userLibraryApi).thenReturn(userLibrary);
      when(() => userLibrary.markFavorite(any())).thenAnswer((_) async {});

      final byNumber = LiveTvGuideViewModel(
        client,
        initialSortBy: ChannelSortBy.number,
      );
      await byNumber.load();
      await byNumber.toggleChannelFavorite('c3');
      expect(byNumber.filteredChannels.map((c) => c.id), ['c1', 'c2', 'c3']);

      userDataSync.reset();
      final favoritesFirst = LiveTvGuideViewModel(
        client,
        initialSortBy: ChannelSortBy.favoritesFirst,
      );
      await favoritesFirst.load();
      await favoritesFirst.toggleChannelFavorite('c3');
      expect(favoritesFirst.filteredChannels.map((c) => c.id), [
        'c3',
        'c1',
        'c2',
      ]);
    },
  );

  test('opening listings appear before a favorites reorder finishes loading', () async {
    stubNumberedChannels(51);
    final vm = LiveTvGuideViewModel(
      client,
      initialSortBy: ChannelSortBy.favoritesFirst,
    );
    addTearDown(vm.dispose);
    final openingReply = Completer<Map<String, dynamic>>();
    final reorderedReply = Completer<Map<String, dynamic>>();
    final requested = <List<String>>[];
    when(() => _guide(liveTv)).thenAnswer((call) {
      requested.add(_requestedIds(call));
      return requested.length == 1 ? openingReply.future : reorderedReply.future;
    });
    final opening = vm.load();
    await pumpEventQueue();
    expect(requested.single, contains('c49'));

    userDataSync.publish(serverChannelKeyFor(client, 'c50'), {'IsFavorite': true});
    vm.syncChannelUserData();
    await pumpEventQueue();
    expect(vm.filteredChannels.first.id, 'c50');
    expect(requested, hasLength(2));
    expect(requested.last, isNot(contains('c49')));

    final observed = <String>[];
    vm.addListener(() => observed.addAll(vm.programsForChannel('c49').map((p) => p.id)));
    openingReply.complete({'Items': [_program('opening-show', 'c49')]});
    await pumpEventQueue();
    final displayedBeforeReorderedReply = observed.contains('opening-show');
    reorderedReply.complete({'Items': []});
    await opening;
    await pumpEventQueue();
    expect(displayedBeforeReorderedReply, isTrue);
  });

  test('a channel number search keeps the All Channels or Favorites surfing lineup', () async {
    _stubChannels(liveTv, [
      for (final id in ['1', '2', '3'])
        {..._channel(id, number: '10$id'), 'UserData': {'IsFavorite': id != '2'}},
    ]);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setChannelQuery('103');
    expect(vm.filteredChannels.single.id, '3');
    expect(vm.surfingChannels.map((c) => c.id), ['1', '2', '3']);
    vm.setFilter(GuideFilter.favorites);
    expect(vm.filteredChannels.single.id, '3');
    expect(vm.surfingChannels.map((c) => c.id), ['1', '3']);
  });

  test('channel favorites follow user-data updates and the favorites filter', () async {
    _stubChannels(liveTv, [_channel('c1'), _channel('c2')]);
    final vm = LiveTvGuideViewModel(client);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    expect(vm.filteredChannels, isEmpty);

    userDataSync.publish(serverChannelKey(client.baseUrl, 'c2'), {'IsFavorite': true});
    vm.syncChannelUserData();
    expect(vm.filteredChannels.map((channel) => channel.id), ['c2']);
    userDataSync.publish(serverChannelKey(client.baseUrl, 'c2'), {'IsFavorite': false});
    vm.syncChannelUserData();
    expect(vm.filteredChannels, isEmpty);
    vm.dispose();
  });

  test('a channel favorited under the favorites filter gets its programs', () async {
    stubNumberedChannels(120);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    expect(vm.hasProgramsFor('c110'), isFalse);
    when(() => _guide(liveTv)).thenAnswer((call) async => {
      'Items': [
        if (_requestedIds(call).contains('c110')) _program('favorite-listing', 'c110'),
      ],
    });
    clearInteractions(liveTv);

    userDataSync.publish(serverChannelKey(client.baseUrl, 'c110'), {'IsFavorite': true});
    vm.syncChannelUserData();
    await pumpEventQueue();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['c110']]);
    expect(vm.programsForChannel('c110').single.id, 'favorite-listing');
  });

  test('an older Favorites top-up does not request a removed station', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        {..._channel('c$i', number: '$i'), 'UserData': {'IsFavorite': true}},
    ]);
    final vm = LiveTvGuideViewModel(client, initialFilter: (GuideFilter.favorites, null));
    addTearDown(vm.dispose);
    await vm.load();
    expect(vm.hasProgramsFor('c49'), isTrue);
    expect(vm.hasProgramsFor('c50'), isFalse);

    final first = Completer<Map<String, dynamic>>();
    final requests = <List<String>>[];
    when(() => _guide(liveTv)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      requests.add(ids);
      if (requests.length == 1) return first.future;
      if (ids.contains('c119')) {
        final options = RequestOptions();
        throw DioException(
          requestOptions: options,
          response: Response(requestOptions: options, statusCode: 403),
        );
      }
      return {'Items': []};
    });
    void unstar(String id) {
      userDataSync.publish(serverChannelKeyFor(client, id), {'IsFavorite': false});
      vm.syncChannelUserData();
    }

    unstar('c0');
    await pumpEventQueue();
    expect(requests.single, [for (var i = 50; i < 100; i++) 'c$i']);
    unstar('c119');
    await pumpEventQueue();
    expect(vm.filteredChannels.any((station) => station.id == 'c119'), isFalse);
    expect(vm.hasProgramsFor('c118'), isTrue);
    first.complete({'Items': []});
    await pumpEventQueue();

    expect(vm.state, GuideState.ready);
    expect(vm.listingsAccessDenied, isFalse);
    expect(requests.expand((ids) => ids), isNot(contains('c119')));
  });

  test('overlapping program requests fetch a channel once', () async {
    stubNumberedChannels(120);
    final vm = LiveTvGuideViewModel(client);
    await vm.load();
    final reply = Completer<Map<String, dynamic>>();
    final requested = <String>[];
    when(() => _guide(liveTv)).thenAnswer((inv) {
      requested.addAll(_requestedIds(inv));
      return reply.future;
    });

    final first = vm.ensureProgramsForChannels(['c110']);
    final second = vm.ensureProgramsForChannels(['c110']);
    reply.complete({
      'Items': [_program('p', 'c110')],
    });
    await Future.wait([first, second]);

    expect(requested, ['c110']);
    expect(vm.programsForChannel('c110').map((p) => p.id), ['p']);
    vm.dispose();
  });

  test('a failed favorite program request is asked again later', () async {
    stubNumberedChannels(120);
    final vm = LiveTvGuideViewModel(client);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    when(() => _guide(liveTv)).thenThrow(Exception('offline'));

    clearInteractions(liveTv);
    userDataSync.publish(serverChannelKey(client.baseUrl, 'c110'), {'IsFavorite': true});
    vm.syncChannelUserData();
    await pumpEventQueue();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['c110']]);
    expect(vm.hasProgramsFor('c110'), isFalse);

    clearInteractions(liveTv);
    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('recovered-c110', 'c110')],
    });
    await vm.ensureProgramsForChannels(['c110']);
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['c110']]);
    expect(vm.programsForChannel('c110').single.id, 'recovered-c110');
    vm.dispose();
  });

  test('a replacement playback lineup starts paging at the first missing channel', () async {
    _stubChannels(liveTv, [_channel('kept'), _channel('old')]);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    expect(vm.programsHighWater, 2);

    vm.usePlaybackLineup([
      GuideChannel.fromRawItem(_channel('new')),
      vm.playbackChannels.firstWhere((c) => c.id == 'kept'),
    ]);
    expect(vm.programsHighWater, 0);
    clearInteractions(liveTv);
    when(() => _guide(liveTv)).thenAnswer((call) async => {
      'Items': [
        if (_requestedIds(call).contains('new')) _program('new-show', 'new'),
      ],
    });
    await vm.loadMorePrograms();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['new']]);
    expect(vm.programsForChannel('new').single.id, 'new-show');
    expect(vm.programsHighWater, 2);
  });

  for (final removeStation in [false, true]) {
    test('pending carousel cards survive a lineup update (removeStation=$removeStation)', () async {
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      final lineup = [for (var i = 0; i < 3; i++) GuideChannel.fromRawItem(_channel('c$i'))];
      vm.usePlaybackLineup(lineup);
      await vm.load(initialChannelIds: ['c0']);
      final pending = Completer<Map<String, dynamic>>();
      final requests = <List<String>>[];
      when(() => _guide(liveTv)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        requests.add(ids);
        if (requests.length == 1) return pending.future;
        return {'Items': [for (final id in ids) _program('new-$id', id)]};
      });

      final visible = vm.ensureProgramsForChannels(['c1', 'c2']);
      await pumpEventQueue();
      expect(requests, [['c1', 'c2']]);
      vm.usePlaybackLineup([
        lineup.first,
        if (!removeStation) lineup[1],
        GuideChannel.fromRawItem(_channel('c2', number: '22')),
      ]);
      pending.complete({'Items': [for (final id in ['c1', 'c2']) _program('old-$id', id)]});
      await visible;

      if (removeStation) {
        expect(requests.last, ['c2']);
        expect(vm.hasProgramsFor('c1'), isFalse);
        expect(vm.programsForChannel('c1'), isEmpty);
        expect(vm.programsForChannel('c2').single.id, 'new-c2');
      } else {
        expect(requests, hasLength(1));
        expect(vm.programsForChannel('c1').single.id, 'old-c1');
        expect(vm.programsForChannel('c2').single.id, 'old-c2');
      }
    });
  }

  test('opening listings survive when the pending time move is canceled', () async {
    stubNumberedChannels(1);
    final start = DateTime(2026, 9, 11, 10);
    final next = start.add(const Duration(minutes: 30));
    final original = Completer<Map<String, dynamic>>();
    final later = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((call) {
      return call.namedArguments[#startDate] == next ? later.future : original.future;
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    final opening = vm.load(windowStart: start);
    await pumpEventQueue();
    final move = vm.setWindowStart(next, paging: true);
    await pumpEventQueue();
    verify(() => _guide(liveTv, start: next)).called(1);
    expect(vm.pendingWindowStart, next);
    vm.cancelPendingPage();
    later.complete({'Items': [_program('later', 'c0', start: next)]});
    original.complete({'Items': [_program('original', 'c0', start: start)]});
    expect(await move, isFalse);
    await opening;
    expect(vm.state, GuideState.ready);
    expect(vm.windowStart, start);
    expect(vm.programsForChannel('c0').single.id, 'original');
  });

  test('a stale scroll denial cannot interrupt a newer Guide time move', () async {
    stubNumberedChannels(51);
    final vm = await loadFilter(GuideFilter.all);
    clearInteractions(liveTv);
    final next = vm.windowEnd;
    final oldReply = Completer<Map<String, dynamic>>();
    final newReply = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((call) {
      final from = call.namedArguments[#startDate] as DateTime;
      return from == next ? newReply.future : oldReply.future;
    });
    final scrolling = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(
      verify(() => _guide(liveTv, start: vm.windowStart, captureChannelIds: true)).captured,
      [['c50']],
    );
    final move = vm.setWindowStart(next);
    await pumpEventQueue();
    final request = RequestOptions();
    oldReply.completeError(
      DioException(requestOptions: request, response: Response(requestOptions: request, statusCode: 403)),
    );
    await scrolling;
    newReply.complete({'Items': [_program('later', 'c0', start: next)]});
    expect(await move, isTrue);
    expect(vm.listingsAccessDenied, isFalse);
    expect(vm.programsForChannel('c0').single.id, 'later');
  });

  for (final filter in [GuideFilter.all, GuideFilter.sports]) {
    test('sorting a Guide with denied listings preserves the denial (${filter.name})', () async {
      stubNumberedChannels(12);
      final request = RequestOptions();
      final denied = DioException(
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 403),
      );
      when(() => _guide(liveTv)).thenAnswer((call) async {
        if (filter == GuideFilter.all || call.namedArguments[#isSports] == true) {
          throw denied;
        }
        return {'Items': []};
      });
      final vm = await loadFilter(filter);
      expect(vm.listingsAccessDenied, isTrue);
      clearInteractions(liveTv);

      vm.setSortBy(ChannelSortBy.name);
      expect(vm.sortBy, ChannelSortBy.name);
      expect(vm.listingsAccessDenied, isTrue);
      await pumpEventQueue();
      verifyNever(() => _guide(liveTv));
    });
  }

  test('a malformed search batch keeps cached stations and offers row Retry', () async {
    stubNumberedChannels(51);
    when(() => _guide(liveTv)).thenAnswer((call) async => {
      'Items': [if (_requestedIds(call).contains('c5')) _program('cached', 'c5')],
    });
    final vm = await loadFilter(GuideFilter.all);
    clearInteractions(liveTv);
    when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': 'malformed listings'});

    vm.setChannelQuery('c5');
    await pumpEventQueue();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['c50']]);
    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c5').single.id, 'cached');
    expect(vm.loadStateFor('c50'), GuideChannelLoadState.failed);

    await vm.retryFailedPrograms();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['c5', 'c50']]);
    expect(vm.programsForChannel('c5').single.id, 'cached');
    expect(vm.loadStateFor('c50'), GuideChannelLoadState.failed);

    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [], 'FailedChannelIds': ['c5'],
    });
    await vm.retryFailedPrograms();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['c5', 'c50']]);
    expect(vm.programsForChannel('c5').single.id, 'cached');
    expect(vm.loadStateFor('c50'), GuideChannelLoadState.loaded);
    expect(vm.programsForChannel('c50'), isEmpty);
  });

  test('a new channel search does not inherit a denied scroll request', () async {
    stubNumberedChannels(51);
    final vm = await loadFilter(GuideFilter.all);
    final oldReply = Completer<Map<String, dynamic>>();
    clearInteractions(liveTv);
    when(() => _guide(liveTv)).thenAnswer((_) => oldReply.future);
    final oldScroll = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['c50']]);

    final searchRequests = <List<String>>[];
    when(() => _guide(liveTv)).thenAnswer((call) async {
      searchRequests.add(_requestedIds(call));
      return {'Items': [_program('search-result', 'c50')]};
    });
    vm.setChannelQuery('c50');
    await pumpEventQueue();
    final request = RequestOptions();
    oldReply.completeError(DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 403),
    ));
    await oldScroll;
    await pumpEventQueue();

    expect(searchRequests, [['c50']]);
    expect(vm.programsForChannel('c50').single.id, 'search-result');
    expect(vm.listingsAccessDenied, isFalse);
  });

  test('a new channel search keeps its own listing when an older scroll replies first', () async {
    stubNumberedChannels(51);
    final vm = await loadFilter(GuideFilter.all);
    final oldReply = Completer<Map<String, dynamic>>();
    final searchReply = Completer<Map<String, dynamic>>();
    final requests = <List<String>>[];
    when(() => _guide(liveTv)).thenAnswer((call) {
      requests.add(_requestedIds(call));
      return requests.length == 1 ? oldReply.future : searchReply.future;
    });

    final oldScroll = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(requests, [['c50']]);
    vm.setChannelQuery('c50');
    await pumpEventQueue();
    expect(requests, [['c50'], ['c50']]);
    oldReply.complete({'Items': [_program('old-scroll', 'c50')]});
    await oldScroll;
    expect(vm.programsForChannel('c50'), isEmpty);
    searchReply.complete({'Items': [_program('current-search', 'c50')]});
    await pumpEventQueue();

    expect(vm.programsForChannel('c50').single.id, 'current-search');
  });

  test('a completed search failure stays retryable after an older scroll succeeds', () async {
    stubNumberedChannels(51);
    final vm = await loadFilter(GuideFilter.all);
    final olderReply = Completer<Map<String, dynamic>>();
    final searchReply = Completer<Map<String, dynamic>>();
    final requests = <List<String>>[];
    when(() => _guide(liveTv)).thenAnswer((call) {
      requests.add(_requestedIds(call));
      return requests.length == 1 ? olderReply.future : searchReply.future;
    });
    final scrolling = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(requests, [['c50']]);
    vm.setChannelQuery('c50');
    await pumpEventQueue();
    expect(requests, [['c50'], ['c50']]);
    searchReply.complete({'Items': [], 'FailedChannelIds': ['c50']});
    await pumpEventQueue();
    expect(vm.loadStateFor('c50'), GuideChannelLoadState.failed);

    olderReply.complete({'Items': [_program('old-scroll', 'c50')]});
    await scrolling;
    expect(vm.loadStateFor('c50'), GuideChannelLoadState.failed);
    expect(vm.programsForChannel('c50'), isEmpty);

    clearInteractions(liveTv);
    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('search-recovered', 'c50', start: vm.windowStart)],
    });
    await vm.retryFailedPrograms();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['c50']]);
    expect(vm.programsForChannel('c50').single.id, 'search-recovered');
  });

  test('canceling a move leaves a denied opening row retryable', () async {
    stubNumberedChannels(1);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    final start = DateTime(2026, 9, 11, 10);
    final opening = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv, start: start)).thenAnswer((_) => opening.future);
    final loading = vm.load(windowStart: start);
    await pumpEventQueue();
    verify(() => _guide(liveTv, start: start)).called(1);
    final next = vm.windowEnd;
    final target = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv, start: next)).thenAnswer((_) => target.future);
    final move = vm.setWindowStart(next, paging: true);
    await pumpEventQueue();
    verify(() => _guide(liveTv, start: next)).called(1);

    final request = RequestOptions();
    opening.completeError(DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 403),
    ));
    await loading;
    vm.cancelPendingPage();
    target.complete({'Items': [_program('canceled', 'c0', start: next)]});
    expect(await move, isFalse);
    expect(vm.windowStart, start);
    expect(vm.listingsAccessDenied, isFalse);
    expect(vm.loadStateFor('c0'), GuideChannelLoadState.failed);

    when(() => _guide(liveTv, start: start)).thenAnswer((_) async => {
      'Items': [_program('recovered', 'c0', start: start)],
    });
    await vm.retryFailedPrograms();
    expect(vm.programsForChannel('c0').single.id, 'recovered');
  });

  test('a recording change during initial paging keeps the target window', () async {
    stubNumberedChannels(1);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    final start = DateTime(2026, 9, 11, 10);
    final opening = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv, start: start)).thenAnswer((_) => opening.future);
    final loading = vm.load(windowStart: start);
    await pumpEventQueue();
    verify(() => _guide(liveTv, start: start)).called(1);
    final next = vm.windowEnd;
    final target = Completer<Map<String, dynamic>>();
    var targetRequests = 0;
    when(() => _guide(liveTv, start: next)).thenAnswer((_) async {
      if (++targetRequests == 1) return target.future;
      return {'Items': [_program('updated', 'c0', start: next)..['TimerId'] = 'timer']};
    });
    final move = vm.setWindowStart(next);
    await pumpEventQueue();
    verify(() => _guide(liveTv, start: next)).called(1);

    final recording = vm.recordingChanged();
    await pumpEventQueue();
    expect(vm.pendingWindowStart, next);
    verifyNever(() => _guide(liveTv, start: start));
    target.complete({'Items': [_program('before-recording', 'c0', start: next)]});
    expect(await move, isTrue);

    opening.complete({'Items': [_program('old', 'c0', start: start)]});
    await Future.wait([loading, recording]);
    expect(targetRequests, 2);
    expect(vm.windowStart, next);
    final program = vm.programsForChannel('c0').single;
    expect(program.id, 'updated');
    expect(program.hasTimer, isTrue);
  });

  test('a denial from the current time move is shown', () async {
    stubNumberedChannels(1);
    final vm = await loadFilter(GuideFilter.all);
    final start = vm.windowStart;
    final next = vm.windowEnd;
    final request = RequestOptions();
    when(() => _guide(liveTv, start: next)).thenAnswer((_) async {
      throw DioException(
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 403),
      );
    });

    expect(await vm.setWindowStart(next), isFalse);
    expect(vm.windowStart, start);
    expect(vm.listingsAccessDenied, isTrue);
  });

  test('Retry waits for a pending time move and refreshes the resulting grid', () async {
    stubNumberedChannels(3);
    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('first', 'c0')], 'FailedChannelIds': ['c1'],
    });
    final vm = await loadFilter(GuideFilter.all);
    final start = vm.windowStart;
    final next = vm.windowEnd;
    final reply = Completer<Map<String, dynamic>>();
    final retries = <(DateTime, List<String>)>[];
    var requestedMove = false;
    when(() => _guide(liveTv)).thenAnswer((call) async {
      final from = call.namedArguments[#startDate] as DateTime;
      final ids = _requestedIds(call);
      if (from == next && !requestedMove) {
        requestedMove = true;
        return reply.future;
      }
      retries.add((from, ids));
      if (from == start) {
        final request = RequestOptions();
        throw DioException(requestOptions: request, response: Response(requestOptions: request, statusCode: 403));
      }
      return {'Items': [_program('retried', 'c2', start: next)]};
    });
    final move = vm.setWindowStart(next);
    await pumpEventQueue();
    final retry = vm.retryFailedPrograms();
    final repeatedRetry = vm.retryFailedPrograms();
    await pumpEventQueue();
    final requestsDuringMove = retries.toList();
    reply.complete({
      'Items': [_program('later', 'c0', start: next)], 'FailedChannelIds': ['c2'],
    });
    final moved = await move;
    await Future.wait([retry, repeatedRetry]);
    expect(requestsDuringMove, isEmpty);
    expect(moved, isTrue);
    expect(retries, hasLength(1));
    expect(retries.single.$1, next);
    expect(retries.single.$2, ['c0', 'c1', 'c2']);
    expect(vm.programsForChannel('c2').single.id, 'retried');
  });

  test('Retry can restart after a replacement on a different station', () async {
    stubNumberedChannels(2);
    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('first', 'c0')], 'FailedChannelIds': ['c1'],
    });
    final vm = await loadFilter(GuideFilter.all);
    final oldReply = Completer<Map<String, dynamic>>();
    var retryRequests = 0;
    when(() => _guide(liveTv)).thenAnswer((call) async {
      if (_requestedIds(call).length == 1) {
        return {'Items': [_program('refreshed', 'c0')]};
      }
      if (++retryRequests == 1) return oldReply.future;
      return {'Items': [_program('retried', 'c1')]};
    });
    final first = vm.retryFailedPrograms();
    await pumpEventQueue();
    expect(await vm.replacePrograms(
      channelIds: ['c0'], from: vm.windowStart, to: vm.windowEnd,
    ), isTrue);
    final stateAfterReplacement = vm.loadStateFor('c1');
    final second = vm.retryFailedPrograms();
    await pumpEventQueue();
    expect(retryRequests, 2);
    oldReply.complete({'Items': []});
    await first;
    await second;

    expect(stateAfterReplacement, GuideChannelLoadState.failed);
    expect(vm.programsForChannel('c1').single.id, 'retried');
  });

  test('row Retry stops after two transport failures and tries later stations first next time', () async {
    stubNumberedChannels(150);
    when(() => _guide(liveTv)).thenThrow(TimeoutException('Tuner unavailable'));
    final vm = await loadFilter(GuideFilter.all);
    await vm.loadMorePrograms();
    await vm.loadMorePrograms();
    expect(vm.loadStateFor('c149'), GuideChannelLoadState.failed);

    final starts = <String>[];
    when(() => _guide(liveTv)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      starts.add(ids.first);
      if (ids.first == 'c0' || ids.first == 'c50') {
        throw TimeoutException('Tuner still unavailable');
      }
      return {'Items': [for (final id in ids) _program('recovered-$id', id)]};
    });
    await vm.retryFailedPrograms();
    expect(starts, ['c0', 'c50']);
    expect(vm.loadStateFor('c149'), GuideChannelLoadState.failed);

    starts.clear();
    await vm.retryFailedPrograms();
    expect(starts, ['c100', 'c0', 'c50']);
    expect(vm.programsForChannel('c149').single.id, 'recovered-c149');
  });

  test('Retry can restart after a time move was canceled', () async {
    stubNumberedChannels(2);
    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('first', 'c0')], 'FailedChannelIds': ['c1'],
    });
    final vm = await loadFilter(GuideFilter.all);
    final next = vm.windowEnd;
    final moveReply = Completer<Map<String, dynamic>>();
    final oldReply = Completer<Map<String, dynamic>>();
    final retryReply = Completer<Map<String, dynamic>>();
    var retryRequests = 0;
    when(() => _guide(liveTv)).thenAnswer((call) {
      if (call.namedArguments[#startDate] == next) return moveReply.future;
      return ++retryRequests == 1 ? oldReply.future : retryReply.future;
    });

    final oldRetry = vm.retryFailedPrograms();
    await pumpEventQueue();
    expect(vm.loadStateFor('c1'), GuideChannelLoadState.loading);
    final move = vm.setWindowStart(next, paging: true);
    await pumpEventQueue();
    vm.cancelPendingPage();
    final stateAfterCancel = vm.loadStateFor('c1');
    final retry = vm.retryFailedPrograms();
    await pumpEventQueue();
    oldReply.complete({'Items': []});
    await oldRetry;
    final stateAfterOldReply = vm.loadStateFor('c1');
    retryReply.complete({'Items': [_program('retried', 'c1')]});
    moveReply.complete({'Items': []});
    expect(await move, isFalse);
    await retry;

    expect(retryRequests, 2);
    expect(stateAfterCancel, GuideChannelLoadState.failed);
    expect(stateAfterOldReply, GuideChannelLoadState.loading);
    expect(vm.programsForChannel('c1').single.id, 'retried');
  });

  test('a group scroll cannot erase a newer Retry failure after canceling a time move', () async {
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async =>
        ChannelGroupLineup({'c0': {'Local'}, 'c1': {'Local'}},
            channels: [_channel('c0'), _channel('c1')]));
    when(() => _guide(api)).thenAnswer((_) async => {
      'Items': [_program('first', 'c0')], 'FailedChannelIds': ['c1'],
    });
    final vm = await loadFilter(GuideFilter.all);
    vm.setGroup('Local');
    await pumpEventQueue();
    expect(vm.loadStateFor('c1'), GuideChannelLoadState.failed);
    final next = vm.windowEnd;
    final moveReply = Completer<Map<String, dynamic>>();
    final oldReply = Completer<Map<String, dynamic>>();
    var reads = 0;
    when(() => _guide(api)).thenAnswer((call) async {
      if (call.namedArguments[#startDate] == next) return moveReply.future;
      if (++reads == 1) return oldReply.future;
      return {'Items': [], 'FailedChannelIds': ['c1']};
    });

    vm.setGroup('Local');
    await pumpEventQueue();
    expect(reads, 1);
    final move = vm.setWindowStart(next, paging: true);
    await pumpEventQueue();
    vm.cancelPendingPage();
    await vm.retryFailedPrograms();
    expect(reads, 2);
    expect(vm.loadStateFor('c1'), GuideChannelLoadState.failed);
    oldReply.complete({'Items': [_program('obsolete', 'c1')]});
    moveReply.complete({'Items': []});
    expect(await move, isFalse);
    await pumpEventQueue();

    expect(vm.loadStateFor('c1'), GuideChannelLoadState.failed);
  });

  test('a row retry denial cannot cancel a time move that started later', () async {
    stubNumberedChannels(2);
    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('first', 'c0')], 'FailedChannelIds': ['c1'],
    });
    final vm = await loadFilter(GuideFilter.all);
    clearInteractions(liveTv);
    final next = vm.windowEnd;
    final oldReply = Completer<Map<String, dynamic>>();
    final newReply = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((call) {
      final from = call.namedArguments[#startDate] as DateTime;
      return from == next ? newReply.future : oldReply.future;
    });
    final retry = vm.retryFailedPrograms();
    await pumpEventQueue();
    expect(
      verify(() => _guide(liveTv, start: vm.windowStart, captureChannelIds: true)).captured,
      [['c0', 'c1']],
    );
    final move = vm.setWindowStart(next);
    await pumpEventQueue();
    final request = RequestOptions();
    oldReply.completeError(
      DioException(requestOptions: request, response: Response(requestOptions: request, statusCode: 403)),
    );
    await retry;
    newReply.complete({'Items': [_program('later', 'c0', start: next)]});
    expect(await move, isTrue);
    expect(vm.listingsAccessDenied, isFalse);
  });

  test('channel search does not join a retry from the previous Guide page', () async {
    stubNumberedChannels(2);
    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('first', 'c0')],
      'FailedChannelIds': ['c1'],
    });
    final vm = await loadFilter(GuideFilter.all);
    expect(vm.loadStateFor('c1'), GuideChannelLoadState.failed);

    final oldReply = Completer<Map<String, dynamic>>();
    clearInteractions(liveTv);
    when(() => _guide(liveTv)).thenAnswer((_) => oldReply.future);
    final retry = vm.retryFailedPrograms();
    await pumpEventQueue();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [['c0', 'c1']]);

    final searchRequests = <List<String>>[];
    when(() => _guide(liveTv)).thenAnswer((call) async {
      searchRequests.add(_requestedIds(call));
      return {'Items': [_program('fresh', 'c1')]};
    });
    vm.setChannelQuery('c1');
    await pumpEventQueue();
    oldReply.complete({'Items': [_program('old', 'c1')]});
    await retry;
    await pumpEventQueue();

    expect(searchRequests, [['c1']]);
    expect(vm.programsForChannel('c1').single.id, 'fresh');
  });

  test('paging fetches the next missing station immediately after a row retry', () async {
    stubNumberedChannels(101);
    final vm = await loadFilter(GuideFilter.all);
    final rest = vm.playbackChannels.skip(50).map((c) => c.id).toList();
    when(() => _guide(liveTv)).thenAnswer((inv) async => {
      'Items': [], 'FailedChannelIds': _requestedIds(inv),
    });
    await vm.ensureProgramsForChannels(rest.take(50).toList());
    expect(vm.hasProgramsFor(rest.first), isFalse);
    when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': []});
    await vm.retryFailedPrograms();
    expect(vm.hasProgramsFor(rest.first), isTrue);
    expect(vm.hasProgramsFor(rest.last), isFalse);

    clearInteractions(liveTv);
    await vm.loadMorePrograms();
    expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured, [[rest.last]]);
    expect(vm.hasProgramsFor(rest.last), isTrue);
  });

  test('a lazy batch waits on a request already out and retries it', () async {
    stubNumberedChannels(120);
    final vm = LiveTvGuideViewModel(client);
    await vm.load();
    expect(vm.programsHighWater, 50);

    final calls =
        <({List<String> ids, Completer<Map<String, dynamic>> reply})>[];
    when(() => _guide(liveTv)).thenAnswer((inv) {
      final reply = Completer<Map<String, dynamic>>();
      calls.add((ids: _requestedIds(inv), reply: reply));
      return reply.future;
    });
    final favorite = vm.ensureProgramsForChannels(['c60']);
    final lazy = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(calls, hasLength(2));
    expect(calls[1].ids, isNot(contains('c60')));

    calls[1].reply.complete({'Items': <dynamic>[]});
    calls[0].reply.completeError(Exception('offline'));
    await expectLater(favorite, throwsException);
    await lazy;
    expect(vm.hasProgramsFor('c60'), isFalse);
    expect(vm.programsHighWater, 50);

    final retry = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(calls.last.ids, ['c60']);
    calls.last.reply.complete({'Items': <dynamic>[]});
    await retry;
    expect(vm.hasProgramsFor('c60'), isTrue);
    expect(vm.programsHighWater, 100);
    vm.dispose();
  });

  test('canceling a queued page during sign-out ends the opening loading state', () async {
    final lineup = Completer<Map<String, dynamic>>();
    final listings = Completer<Map<String, dynamic>>();
    when(() => _channelsRequest(liveTv)).thenAnswer((_) => lineup.future);
    when(() => _guide(liveTv)).thenAnswer((_) => listings.future);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    final opening = vm.load();
    const shift = Duration(minutes: 30);
    final shiftedStart = vm.windowStart.add(shift);
    final page = vm.shiftWindow(shift);
    lineup.complete({'Items': [_channel('c0')]});
    await pumpEventQueue();
    expect(vm.state, GuideState.loading);
    verify(() => _guide(liveTv, start: shiftedStart)).called(1);
    userDataSync.reset();
    listings.complete({'Items': []});
    expect(await page, isFalse);
    await opening;
    expect(vm.state, GuideState.ready);
  });

  test('a lineup from before a user switch is dropped and reloaded on entry', () async {
    final reply = Completer<Map<String, dynamic>>();
    when(() => _channelsRequest(liveTv)).thenAnswer((_) => reply.future);
    final vm = LiveTvGuideViewModel(client, now: () => DateTime(2026, 9, 11, 10, 10));
    final loading = vm.load();
    await pumpEventQueue();

    userDataSync.reset();
    reply.complete({
      'Items': [
        {
          ..._channel('c1'),
          'UserData': {'IsFavorite': true},
        },
      ],
    });
    await loading;

    expect(userDataSync.favoriteFor(serverChannelKey(client.baseUrl, 'c1')), isNull);
    expect(userDataSync.favoriteFor('c1'), isNull);
    expect(vm.state, GuideState.ready);
    expect(vm.playbackChannels, isEmpty);
    _stubChannels(liveTv, [_channel('new')]);
    await vm.reloadIfStale();
    expect(vm.filteredChannels.map((channel) => channel.id), ['new']);
    vm.dispose();
  });

  test('re-entering All reloads the lineup after a session change during the first listings', () async {
    final now = DateTime(2026, 9, 11, 10);
    final grouped = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(grouped);
    when(() => grouped.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => ChannelGroupLineup({'old': {'Old group'}}, channels: [_channel('old')]),
    );
    final pending = Completer<Map<String, dynamic>>();
    when(() => _guide(grouped)).thenAnswer((_) => pending.future);
    final vm = LiveTvGuideViewModel(client, now: () => now);
    addTearDown(vm.dispose);
    final opening = vm.load();
    await pumpEventQueue();
    verify(() => _guide(grouped)).called(1);
    expect(vm.availableGroups, ['Old group']);

    userDataSync.reset();
    pending.complete({'Items': [_program('old-show', 'old', start: now)]});
    await opening;
    expect(vm.programsForChannel('old'), isEmpty);
    expect(vm.filteredChannels, isEmpty);
    expect(vm.availableGroups, isEmpty);

    when(() => client.userId).thenReturn('new-viewer');
    when(() => grouped.getChannelGroups(userId: 'new-viewer')).thenAnswer(
      (_) async => ChannelGroupLineup({'new': {'New group'}}, channels: [_channel('new')]),
    );
    when(() => _guide(grouped)).thenAnswer((call) async {
      expect(call.namedArguments[#userId], 'new-viewer');
      return {'Items': [_program('new-show', 'new', start: now)]};
    });
    await vm.reloadIfStale();
    verify(() => grouped.getChannelGroups(userId: 'new-viewer')).called(1);
    expect(vm.filteredChannels.map((channel) => channel.id), ['new']);
    expect(vm.availableGroups, ['New group']);
    expect(vm.programsForChannel('new').single.id, 'new-show');
  });

  group('category filters', () {
    test('a failed time move lets the Sports search read its later matches', () async {
      const sports = GuideFilter.sports;
      final start = DateTime.utc(2026, 9, 11, 10);
      _stubChannels(liveTv, [
        for (var i = 0; i <= 400; i++)
          {..._channel('c$i', number: '$i'), if (i >= 200) 'Name': 'Weekend $i'},
      ]);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports, start: start);
      expect(vm.filteredChannels, hasLength(200));
      final target = vm.windowEnd;
      final firstSearch = Completer<Map<String, dynamic>>();
      clearInteractions(liveTv);
      when(() => _guide(liveTv, category: sports, start: start)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        if (ids.contains('c200')) return firstSearch.future;
        return {'Items': [
          if (ids.contains('c400')) _program('match', 'c400', isSports: true, start: start),
        ]};
      });
      when(() => _guide(liveTv, category: sports, start: target))
          .thenThrow(TimeoutException('New listings unavailable'));
      vm.setChannelQuery('Weekend');
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, start: start, captureChannelIds: true)).captured,
          [[for (var i = 200; i < 400; i++) 'c$i']]);
      expect(await vm.setWindowStart(target), isFalse);
      firstSearch.complete({'Items': []});
      await pumpEventQueue();

      expect(vm.windowStart, start);
      expect(vm.filteredChannels.map((channel) => channel.id), ['c400']);
    });

    test('Sports Retry leaves the next page to the scroll already loading it', () async {
      stubNumberedChannels(401);
      final nextPage = Completer<Map<String, dynamic>>();
      var pageReads = 0;
      var recovering = false;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        if (ids.contains('c400')) {
          pageReads++;
          return pageReads == 1 ? await nextPage.future : {'Items': []};
        }
        if (ids.contains('c200')) {
          if (!recovering) throw TimeoutException('Unavailable');
          return {'Items': [_program('recovered', 'c200', isSports: true)]};
        }
        return {'Items': [if (ids.contains('c0')) _program('first', 'c0', isSports: true)]};
      });
      final vm = await loadFilter(GuideFilter.sports);
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(vm.filteredChannels.map((c) => c.id), ['c0']);
      final scrolling = vm.loadMorePrograms();
      await pumpEventQueue();
      expect(pageReads, 1);
      recovering = true;
      final retry = vm.retryFailedCategoryListings();
      await pumpEventQueue();
      expect(vm.programsForChannel('c200').single.id, 'recovered');
      nextPage.complete({'Items': [_program('next', 'c400', isSports: true)]});
      await Future.wait([scrolling, retry]);
      expect(pageReads, 1);
      expect(vm.filteredChannels.map((c) => c.id), ['c0', 'c200', 'c400']);
      expect(vm.hasFailedCategoryListings, isFalse);
    });

    for (final retry in [false, true]) {
      test('an older Sports ${retry ? 'page retry' : 'page'} denial keeps a newer station result', () async {
        const sports = GuideFilter.sports;
        stubNumberedChannels(201);
        when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
        final vm = await loadFilter(sports);
        final oldPage = Completer<Map<String, dynamic>>();
        var reads = 0;
        when(() => _guide(liveTv, category: sports)).thenAnswer((call) async {
          expect(_requestedIds(call), ['c200']);
          reads++;
          if (retry && reads == 1) return {'Items': [], 'FailedChannelIds': ['c200']};
          if (reads == (retry ? 2 : 1)) return oldPage.future;
          return {'Items': [_program('newer-result', 'c200', isSports: true)]};
        });

        final paging = vm.loadMorePrograms();
        await pumpEventQueue();
        expect(reads, retry ? 2 : 1);
        expect(await vm.ensureCategoryChannel('c200'), isTrue);
        expect(vm.programsForChannel('c200').single.id, 'newer-result');

        final request = RequestOptions();
        oldPage.completeError(DioException(
          requestOptions: request,
          response: Response(requestOptions: request, statusCode: 403),
        ));
        await paging;
        expect(vm.listingsAccessDenied, isFalse);
        expect(vm.programsForChannel('c200').single.id, 'newer-result');
      });
    }


    test('an older manual Sports Retry denial keeps a newer station result', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(1);
      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
        'Items': [],
        'FailedChannelIds': ['c0'],
      });
      final vm = await loadFilter(sports);
      expect(vm.hasFailedCategoryListings, isTrue);
      final oldRetry = pendingGuide(sports);
      clearInteractions(liveTv);
      final retrying = vm.retryFailedCategoryListings();
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured, [['c0']]);
      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
        'Items': [_program('newer-station', 'c0', isSports: true)],
      });
      expect(await vm.ensureCategoryChannel('c0'), isTrue);
      expect(vm.programsForChannel('c0').single.id, 'newer-station');

      final request = RequestOptions();
      oldRetry.completeError(DioException(
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 403),
      ));
      await retrying;
      expect(vm.listingsAccessDenied, isFalse);
      expect(vm.programsForChannel('c0').single.id, 'newer-station');
    });


    for (final manual in [false, true]) {
      test('a partly stale ${manual ? 'manual' : 'automatic'} Sports Retry denial hides results but keeps newer cache entries', () async {
        const sports = GuideFilter.sports;
        final recovered = manual ? 'c0' : 'c200';
        final denied = manual ? 'c1' : 'c201';
        final batch = [recovered, denied];
        stubNumberedChannels(manual ? 2 : 202);
        when(() => _guide(liveTv, category: sports)).thenAnswer(
          manual
              ? (call) async => {
                  'Items': [
                    if (_requestedIds(call).contains(denied)) _program('cached', denied, isSports: true),
                  ],
                  'FailedChannelIds': [recovered],
                }
              : _serverFiltered((_) => true),
        );
        final vm = await loadFilter(sports);
        if (manual) expect(vm.programsForChannel(denied).single.id, 'cached');

        final older = Completer<Map<String, dynamic>>();
        var batchReads = 0;
        when(() => _guide(liveTv, category: sports)).thenAnswer((call) async {
          expect(_requestedIds(call), batch);
          if (++batchReads == 1 && !manual) return {'Items': [], 'FailedChannelIds': batch};
          return older.future;
        });
        final retrying = manual ? vm.retryFailedCategoryListings() : vm.loadMorePrograms();
        await pumpEventQueue();
        expect(batchReads, manual ? 1 : 2);
        when(() => _guide(liveTv, category: sports)).thenAnswer((call) async {
          expect(_requestedIds(call), [recovered]);
          return {'Items': [_program('newer', recovered, isSports: true)]};
        });
        expect(await vm.ensureCategoryChannel(recovered), isTrue);

        final request = RequestOptions();
        older.completeError(DioException(
          requestOptions: request,
          response: Response(requestOptions: request, statusCode: 403),
        ));
        await retrying;
        expect(vm.listingsAccessDenied, isTrue);
        expect(vm.filteredChannels, isEmpty);
        expect(vm.surfingChannels, isEmpty);
        expect(vm.programsForChannel(recovered).map((program) => program.id), ['newer']);
        expect(vm.programsForChannel(denied), isEmpty);
      });
    }

    test('an old Sports page denial cannot cancel a time move', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      clearInteractions(liveTv);
      final oldPage = pendingGuide(sports);
      final scrolling = vm.loadMorePrograms();
      await pumpEventQueue();
      expect(
        verify(() => _guide(liveTv, category: sports, start: vm.windowStart,
            captureChannelIds: true)).captured,
        [['c200']],
      );
      final next = vm.windowEnd;
      final newPage = pendingGuide(sports);
      final move = vm.setWindowStart(next);
      await pumpEventQueue();
      final request = RequestOptions();
      oldPage.completeError(
        DioException(requestOptions: request, response: Response(requestOptions: request, statusCode: 403)),
      );
      await scrolling;
      newPage.complete({'Items': [_program('next', 'c0', start: next, isSports: true)]});
      expect(await move, isTrue);
      expect(vm.listingsAccessDenied, isFalse);
      expect(vm.programsForChannel('c0').single.id, 'next');
    });

    test('an opening Sports denial cannot replace a pending time move', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(1);
      final vm = await loadFilter(GuideFilter.all);
      final start = vm.windowStart;
      final next = vm.windowEnd;
      final opening = Completer<Map<String, dynamic>>();
      final target = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv, category: sports, start: start))
          .thenAnswer((_) => opening.future);
      when(() => _guide(liveTv, category: sports, start: next))
          .thenAnswer((_) => target.future);

      vm.setFilter(sports);
      await pumpEventQueue();
      verify(() => _guide(liveTv, category: sports, start: start)).called(1);
      final move = vm.setWindowStart(next);
      await pumpEventQueue();
      verify(() => _guide(liveTv, category: sports, start: next)).called(1);
      final request = RequestOptions();
      opening.completeError(DioException(
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 403),
      ));
      await pumpEventQueue();
      expect(vm.state, isNot(GuideState.error));
      expect(vm.pendingWindowStart, next);

      target.complete({
        'Items': [_program('new-window', 'c0', start: next, isSports: true)],
      });
      expect(await move, isTrue);
      expect(vm.programsForChannel('c0').single.id, 'new-window');
    });

    test('an old Sports page does not start a retry after a time move', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: sports))
          .thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      final start = vm.windowStart;
      final next = vm.windowEnd;
      final oldPage = Completer<Map<String, dynamic>>();
      final target = Completer<Map<String, dynamic>>();
      var oldReads = 0;
      when(() => _guide(liveTv, category: sports, start: start))
          .thenAnswer((_) async {
        if (++oldReads == 1) return oldPage.future;
        final request = RequestOptions();
        throw DioException(
          requestOptions: request,
          response: Response(requestOptions: request, statusCode: 403),
        );
      });
      when(() => _guide(liveTv, category: sports, start: next))
          .thenAnswer((_) => target.future);

      final scrolling = vm.loadMorePrograms();
      await pumpEventQueue();
      expect(oldReads, 1);
      final move = vm.setWindowStart(next);
      await pumpEventQueue();
      verify(() => _guide(liveTv, category: sports, start: next)).called(1);
      oldPage.complete({'Items': [], 'FailedChannelIds': ['c200']});
      await scrolling;
      expect(oldReads, 1);
      expect(vm.pendingWindowStart, next);

      target.complete({
        'Items': [_program('new-window', 'c0', start: next, isSports: true)],
      });
      expect(await move, isTrue);
      expect(vm.programsForChannel('c0').single.id, 'new-window');
    });

    test('a Sports focus lookup during a move cannot apply an old denial', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: sports))
          .thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      clearInteractions(liveTv);
      final start = vm.windowStart;
      final next = vm.windowEnd;
      final target = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv, category: sports, start: next))
          .thenAnswer((_) => target.future);
      final request = RequestOptions();
      when(() => _guide(liveTv, category: sports, start: start))
          .thenAnswer((_) async => throw DioException(
            requestOptions: request,
            response: Response(requestOptions: request, statusCode: 401),
          ));

      final move = vm.setWindowStart(next);
      await pumpEventQueue();
      verify(() => _guide(liveTv, category: sports, start: next)).called(1);
      expect(await vm.ensureCategoryChannel('c200'), isFalse);
      expect(
        verify(() => _guide(liveTv, category: sports, start: start,
            captureChannelIds: true)).captured,
        [['c200']],
      );
      expect(vm.pendingWindowStart, next);
      expect(vm.listingsAccessDenied, isFalse);

      target.complete({
        'Items': [_program('new-window', 'c0', start: next, isSports: true)],
      });
      expect(await move, isTrue);
      expect(vm.programsForChannel('c0').single.id, 'new-window');
    });

    test('Sports Retry refreshes the new window and retains a working row on failure', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(2);
      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
        'Items': [_program('old-window', 'c0', isSports: true)],
        'FailedChannelIds': ['c1'],
      });
      final vm = await loadFilter(sports);
      expect(vm.hasFailedCategoryListings, isTrue);
      final start = vm.windowStart;
      final next = vm.windowEnd;
      final target = Completer<Map<String, dynamic>>();
      final reads = <List<String>>[];
      when(() => _guide(liveTv, category: sports, start: next))
          .thenAnswer((call) async {
        reads.add(_requestedIds(call));
        if (reads.length == 1) return target.future;
        return {
          'Items': [_program('recovered', 'c0', start: next, isSports: true)],
          'FailedChannelIds': ['c1'],
        };
      });
      clearInteractions(liveTv);

      final move = vm.setWindowStart(next);
      await pumpEventQueue();
      expect(reads, [['c0', 'c1']]);
      final retry = vm.retryFailedCategoryListings();
      await pumpEventQueue();
      verifyNever(() => _guide(liveTv, category: sports, start: start));
      target.complete({
        'Items': [_program('new-window', 'c1', start: next, isSports: true)],
        'FailedChannelIds': ['c0'],
      });
      expect(await move, isTrue);
      await retry;
      expect(reads, [['c0', 'c1'], ['c0', 'c1']]);
      expect(vm.programsForChannel('c0').single.id, 'recovered');
      expect(vm.programsForChannel('c1').single.id, 'new-window');
    });

    test('Sports Retry asks for the station in the current search', () async {
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async => {
        'Items': [], 'FailedChannelIds': _requestedIds(inv),
      });
      final vm = await loadFilter(GuideFilter.sports);
      vm.setChannelQuery('c200');
      await pumpEventQueue();
      expect(vm.hasFailedCategoryListings, isTrue);
      final reads = <String>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        reads.addAll(ids);
        if (ids.contains('c0')) throw const FormatException('Bad listing');
        return {'Items': [_program('recovered', 'c200', isSports: true)]};
      });
      await vm.retryFailedCategoryListings();
      expect(reads, ['c200']);
      expect(vm.programsForChannel('c200').single.id, 'recovered');
    });

    for (final timeout in [false, true]) {
      test('Retry recovers a failed off-page category lookup (timeout: $timeout)', () async {
        stubNumberedChannels(201);
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(_serverFiltered((_) => true));
        final vm = await loadFilter(GuideFilter.sports);
        final requested = <List<String>>[];
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
          requested.add(_requestedIds(inv));
          if (requested.length == 1) {
            if (timeout) throw TimeoutException('station listings');
            return {'Items': [], 'FailedChannelIds': ['c200']};
          }
          return {
            'Items': [
              for (final id in requested.last)
                _program(id == 'c200' ? 'recovered' : 'refreshed-$id', id, isSports: true),
            ],
          };
        });
        expect(vm.hasFailedCategoryListings, isFalse);
        expect(await vm.ensureCategoryChannel('c200'), isFalse);
        expect(vm.hasFailedCategoryListings, isTrue);
        await vm.retryFailedCategoryListings();
        expect(requested, [
          ['c200'],
          ['c200', for (var i = 0; i < 199; i++) 'c$i'],
          ['c199'],
        ]);
        expect(vm.programsForChannel('c200').single.id, 'recovered');
        expect(vm.hasFailedCategoryListings, isFalse);
      });
    }

    test('a window move includes an out-of-page Sports station found while it loads', () async {
      stubNumberedChannels(251);
      final start = DateTime.utc(2026, 9, 11, 10);
      final next = start.add(const Duration(hours: 3));
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(GuideFilter.sports, start: start);
      final firstBatch = Completer<Map<String, dynamic>>();
      final requests = <List<String>>[];
      when(() => _guide(liveTv, category: GuideFilter.sports, start: next)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        requests.add(ids);
        if (requests.length == 1) return firstBatch.future;
        return {'Items': [for (final id in ids) _program('later-$id', id, start: next, isSports: true)]};
      });
      final move = vm.setWindowStart(next);
      await pumpEventQueue();
      expect(await vm.ensureCategoryChannel('c250'), isTrue);
      firstBatch.complete({
        'Items': [for (var i = 0; i < 24; i++) _program('next$i', 'c$i', start: next, isSports: true)],
      });
      expect(await move, isTrue);
      expect(requests.map((ids) => ids.length), [200, 1]);
      expect(vm.programsForChannel('c250').single.id, 'later-c250');
    });

    test('an older focus lookup cannot restore a station the next Sports page ruled out', () async {
      stubNumberedChannels(220);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(GuideFilter.sports);
      final held = pendingGuide(GuideFilter.sports);
      clearInteractions(liveTv);
      final lookup = vm.ensureCategoryChannel('c200');
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: GuideFilter.sports, captureChannelIds: true)).captured, [['c200']]);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((_) async => {'Items': []});
      await vm.loadMorePrograms();
      expect(vm.surfingChannels.any((c) => c.id == 'c200'), isFalse);
      held.complete({'Items': [_program('old-match', 'c200', isSports: true)]});
      expect(await lookup, isFalse);
      expect(vm.surfingChannels.any((c) => c.id == 'c200'), isFalse);
    });

    test('a newer Sports page can remove a match from a completed older focus lookup', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(220);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      clearInteractions(liveTv);
      final focus = pendingGuide(sports);
      final lookup = vm.ensureCategoryChannel('c200');
      await pumpEventQueue();
      final page = pendingGuide(sports);
      final nextPage = vm.loadMorePrograms();
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured, [
        ['c200'], [for (var i = 200; i < 220; i++) 'c$i'],
      ]);
      focus.complete({'Items': [_program('older-match', 'c200', isSports: true)]});
      expect(await lookup, isTrue);
      page.complete({'Items': []});
      await nextPage;
      expect(vm.surfingChannels.any((channel) => channel.id == 'c200'), isFalse);
    });

    test('an older Sports focus lookup cannot erase a failed next page', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(220);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      final held = pendingGuide(sports);
      clearInteractions(liveTv);
      final lookup = vm.ensureCategoryChannel('c200');
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured, [['c200']]);

      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
        'Items': [],
        'FailedChannelIds': ['c200'],
      });
      await vm.loadMorePrograms();
      expect(vm.hasFailedCategoryListings, isTrue);

      held.complete({'Items': [_program('old-match', 'c200', isSports: true)]});
      expect(await lookup, isFalse);
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(vm.surfingChannels.any((channel) => channel.id == 'c200'), isFalse);
    });

    test('an older Sports page cannot clear a newer focus lookup failure', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(220);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      final held = pendingGuide(sports);
      clearInteractions(liveTv);
      final page = vm.loadMorePrograms();
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured, [
        [for (var i = 200; i < 220; i++) 'c$i'],
      ]);

      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
        'Items': [],
        'FailedChannelIds': ['c200'],
      });
      expect(await vm.ensureCategoryChannel('c200'), isFalse);
      expect(vm.hasFailedCategoryListings, isTrue);
      held.complete({'Items': [_program('old-match', 'c200', isSports: true)]});
      await page;
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(vm.programsForChannel('c200'), isEmpty);
    });

    test('a broken off-page Sports focus reply is available to Retry', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      expect(vm.filteredChannels.any((channel) => channel.id == 'c200'), isFalse);

      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {'Items': 'broken'});
      expect(await vm.ensureCategoryChannel('c200'), isFalse);
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(vm.filteredChannels.any((channel) => channel.id == 'c200'), isFalse);

      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      await vm.retryFailedCategoryListings();
      expect(vm.hasFailedCategoryListings, isFalse);
      expect(vm.programsForChannel('c200').single.id, 'p-c200');
    });

    test('an older Sports page cannot remove the station just found for focus', () async {
      stubNumberedChannels(220);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(GuideFilter.sports);
      final held = pendingGuide(GuideFilter.sports);
      clearInteractions(liveTv);
      final page = vm.loadMorePrograms();
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: GuideFilter.sports, captureChannelIds: true)).captured, [
        [for (var i = 200; i < 220; i++) 'c$i'],
      ]);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(_serverFiltered((_) => true));
      expect(await vm.ensureCategoryChannel('c200'), isTrue);
      held.complete({'Items': []});
      await page;
      expect(vm.filteredChannels.any((c) => c.id == 'c200'), isTrue);
    });

    for (final retry in [false, true]) {
      test('an older Sports response cannot clear a newer match marked for Retry (retry: $retry)', () async {
        const sports = GuideFilter.sports;
        stubNumberedChannels(201);
        when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
        final vm = await loadFilter(sports);
        if (retry) {
          when(() => _guide(liveTv, category: sports)).thenAnswer(
            (_) async => {'Items': [], 'FailedChannelIds': ['c200']},
          );
          expect(await vm.ensureCategoryChannel('c200'), isFalse);
        }
        notifyLiveTvRecordingsChanged();
        clearInteractions(liveTv);
        final held = pendingGuide(sports);
        final older = retry ? vm.retryFailedCategoryListings() : vm.loadMorePrograms();
        await pumpEventQueue();
        expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured,
            [['c200', if (retry) for (var i = 0; i < 199; i++) 'c$i']]);

        when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
        expect(await vm.ensureCategoryChannel('c200'), isTrue);
        when(() => _guide(liveTv, category: sports)).thenAnswer((call) async {
          final ids = _requestedIds(call);
          return {
            'Items': [for (final id in ids.where((id) => id != 'c200')) _program('p-$id', id, isSports: true)],
            if (ids.contains('c200')) 'FailedChannelIds': ['c200'],
          };
        });
        await vm.reloadIfRecordingsChanged();
        expect(vm.hasFailedCategoryListings, isTrue);
        expect(vm.programsForChannel('c200').single.id, 'p-c200');

        held.complete({'Items': []});
        await older;
        expect(vm.hasFailedCategoryListings, isTrue);
        expect(vm.programsForChannel('c200').single.id, 'p-c200');
      });
    }

    test('a newer focus lookup can find a Sports match after an older page completes', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(220);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      clearInteractions(liveTv);
      final page = pendingGuide(sports);
      final paging = vm.loadMorePrograms();
      await pumpEventQueue();
      final focus = pendingGuide(sports);
      final lookup = vm.ensureCategoryChannel('c200');
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured, [
        [for (var i = 200; i < 220; i++) 'c$i'], ['c200'],
      ]);
      page.complete({'Items': []});
      await paging;
      focus.complete({'Items': [_program('newer-match', 'c200', isSports: true)]});
      expect(await lookup, isTrue);
      expect(vm.filteredChannels.any((channel) => channel.id == 'c200'), isTrue);
    });

    test('category Retry pauses after two transport failures and starts with untouched stations next', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(800);
      // Keep the first batch visible while later scrolling visits failed batches.
      when(() => _guide(liveTv, category: sports)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        if (!ids.contains('c0')) throw TimeoutException('Tuner unavailable');
        return {'Items': [for (final id in ids) _program('first-$id', id, isSports: true)]};
      });
      final vm = await loadFilter(sports);
      for (var i = 0; i < 3; i++) {
        await vm.loadMorePrograms();
      }
      expect(vm.hasMorePrograms, isFalse);
      expect(vm.hasFailedCategoryListings, isTrue);

      final attempts = <String>[];
      when(() => _guide(liveTv, category: sports)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        attempts.add(ids.first);
        if (!ids.contains('c600')) throw TimeoutException('Tuner still unavailable');
        return {'Items': [_program('recovered', 'c600', isSports: true)]};
      });
      await vm.retryFailedCategoryListings();
      expect(attempts, ['c200', 'c400']);
      expect(vm.filteredChannels.any((channel) => channel.id == 'c600'), isFalse);
      attempts.clear();
      await vm.retryFailedCategoryListings();
      expect(attempts.first, 'c600');
      expect(vm.filteredChannels.any((channel) => channel.id == 'c600'), isTrue);
      expect(vm.hasFailedCategoryListings, isTrue);
    });

    test('a recording refresh checks later stations when the last Sports rows disappear', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((id) => id != 'c200'));
      final vm = await loadFilter(sports, start: DateTime.utc(2026, 9, 11, 10));
      expect(vm.filteredChannels, isNotEmpty);
      expect(vm.hasMorePrograms, isTrue);

      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((id) => id == 'c200'));
      clearInteractions(liveTv);
      await vm.recordingChanged();
      expect(vm.filteredChannels.map((station) => station.id), ['c200']);
      expect(vm.hasMorePrograms, isFalse);
      expect(
        verify(() => _guide(
          liveTv,
          category: sports,
          start: vm.windowStart,
          end: vm.windowEnd,
          captureChannelIds: true,
        )).captured.last,
        ['c200'],
      );
    });

    test('a recording refresh resumes an empty Sports category after an old page settles', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((id) => id != 'c200'));
      final vm = await loadFilter(sports);
      expect(await vm.setWindowStart(vm.windowEnd), isTrue);
      expect(vm.hasMorePrograms, isTrue);
      final displayedStart = vm.windowStart;
      final held = pendingGuide(sports);
      clearInteractions(liveTv);
      final scroll = vm.loadMorePrograms();
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, start: displayedStart, captureChannelIds: true)).captured, [['c200']]);

      when(() => _guide(liveTv, category: sports)).thenAnswer((call) async {
        final start = call.namedArguments[#startDate] as DateTime;
        return {
          'Items': [
            if (_requestedIds(call).contains('c200'))
              _program('recovered-sports', 'c200', start: start, isSports: true),
          ],
        };
      });
      final recording = vm.recordingChanged();
      await pumpEventQueue();
      expect(vm.filteredChannels, isEmpty);
      held.complete({'Items': [_program('stale-sports', 'c200', start: displayedStart, isSports: true)]});
      await Future.wait([scroll, recording]);
      expect(vm.filteredChannels.map((station) => station.id), ['c200']);
      final recovered = vm.programsForChannel('c200').single;
      expect(recovered.id, 'recovered-sports');
      expect(recovered.startDate.isAtSameMomentAs(vm.windowStart), isTrue);
    });

    test('an empty Sports category resumes after a superseded Retry ends', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(401);
      when(() => _guide(liveTv, category: sports)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        if (ids.contains('c200')) throw TimeoutException('Listings unavailable');
        return {'Items': [if (ids.contains('c0')) _program('last-sports', 'c0', isSports: true)]};
      });
      final vm = await loadFilter(sports);
      expect(vm.filteredChannels.single.id, 'c0');
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(vm.hasMorePrograms, isTrue);

      final held = pendingGuide(sports);
      clearInteractions(liveTv);
      final retry = vm.retryFailedCategoryListings();
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured, [
        [for (var i = 200; i < 400; i++) 'c$i'],
      ]);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((id) => id == 'c400'));
      final recording = vm.recordingChanged();
      await pumpEventQueue();
      expect(vm.filteredChannels, isEmpty);
      held.complete({'Items': []});
      await Future.wait([retry, recording]);
      expect(vm.filteredChannels.single.id, 'c400');
    });

    test('a failed next Sports page leaves the recording refresh pending', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      expect(vm.filteredChannels, isNotEmpty);
      expect(vm.hasMorePrograms, isTrue);

      when(() => _guide(liveTv, category: sports)).thenAnswer((call) async => {
        'Items': [],
        if (_requestedIds(call).contains('c200')) 'FailedChannelIds': ['c200'],
      });
      await vm.recordingChanged();
      expect(vm.filteredChannels, isEmpty);
      expect(vm.hasFailedCategoryListings, isTrue);

      clearInteractions(liveTv);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      await vm.reloadIfRecordingsChanged();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured,
          [['c200']]);
      expect(vm.filteredChannels.single.id, 'c200');
      expect(vm.hasFailedCategoryListings, isFalse);
    });

    test('a later Sports lookup can replace an earlier Retry with no match', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(2);
      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
        'Items': [_program('existing', 'c0', isSports: true)],
        'FailedChannelIds': ['c1'],
      });
      final vm = await loadFilter(sports);
      expect(vm.hasFailedCategoryListings, isTrue);
      clearInteractions(liveTv);
      final retryReply = pendingGuide(sports);
      final retry = vm.retryFailedCategoryListings();
      await pumpEventQueue();
      final lookupReply = pendingGuide(sports);
      final lookup = vm.ensureCategoryChannel('c1');
      await pumpEventQueue();
      verify(() => _guide(liveTv, category: sports)).called(2);
      retryReply.complete({'Items': []});
      await retry;
      lookupReply.complete({'Items': [_program('newer-match', 'c1', isSports: true)]});
      expect(await lookup, isTrue);
      expect(vm.programsForChannel('c1').single.id, 'newer-match');
    });

    test('a recording refresh keeps a Sports station recovered while it was waiting', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(2);
      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
        'Items': [_program('old', 'c0', isSports: true)], 'FailedChannelIds': ['c1'],
      });
      final vm = await loadFilter(sports);
      expect(vm.hasFailedCategoryListings, isTrue);
      final held = pendingGuide(sports);
      final refresh = vm.recordingChanged();
      await pumpEventQueue();
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      expect(await vm.ensureCategoryChannel('c1'), isTrue);
      held.complete({'Items': []});
      await refresh;
      expect(vm.filteredChannels.map((c) => c.id), ['c1']);
      expect(vm.hasFailedCategoryListings, isFalse);
    });

    test('an older Sports focus lookup preserves a newer refresh failure', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(2);
      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
        'Items': [_program('airing', 'c0', isSports: true)],
        'FailedChannelIds': ['c1'],
      });
      final vm = await loadFilter(sports);
      notifyLiveTvRecordingsChanged();
      final held = pendingGuide(sports);
      clearInteractions(liveTv);
      final lookup = vm.ensureCategoryChannel('c1');
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured,
          [['c1']]);
      when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
        'Items': [_program('airing', 'c0', isSports: true)],
        'FailedChannelIds': ['c1'],
      });
      await vm.reloadIfRecordingsChanged();
      held.complete({'Items': [_program('old', 'c1', isSports: true)]});
      expect(await lookup, isFalse);
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(vm.programsForChannel('c1'), isEmpty);
    });

    test('a failed Sports Retry takes priority over an older station lookup', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      when(() => _guide(liveTv, category: sports)).thenThrow(TimeoutException('Listings unavailable'));
      expect(await vm.ensureCategoryChannel('c200'), isFalse);
      expect(vm.hasFailedCategoryListings, isTrue);

      final held = pendingGuide(sports);
      clearInteractions(liveTv);
      final lookup = vm.ensureCategoryChannel('c200');
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured, [['c200']]);

      when(() => _guide(liveTv, category: sports)).thenThrow(TimeoutException('Retry timed out'));
      await vm.retryFailedCategoryListings();
      expect(verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured, [
        ['c200', for (var i = 0; i < 199; i++) 'c$i'],
        ['c199'],
      ]);
      held.complete({'Items': [_program('old-match', 'c200', isSports: true)]});

      expect(await lookup, isFalse);
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(vm.programsForChannel('c200'), isEmpty);
    });

    test('an older Sports Retry keeps a station recovered while it was waiting', () async {
      stubNumberedChannels(2);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((_) async => {
        'Items': [], 'FailedChannelIds': ['c1'],
      });
      final vm = await loadFilter(GuideFilter.sports);
      expect(vm.hasFailedCategoryListings, isTrue);
      final held = pendingGuide(GuideFilter.sports);
      clearInteractions(liveTv);
      final retry = vm.retryFailedCategoryListings();
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: GuideFilter.sports, captureChannelIds: true)).captured, [['c1']]);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(_serverFiltered((_) => true));
      expect(await vm.ensureCategoryChannel('c1'), isTrue);
      held.complete({'Items': []});
      await retry;
      expect(vm.filteredChannels.map((c) => c.id), ['c1']);
      expect(vm.hasFailedCategoryListings, isFalse);
    });

    for (final outcome in ['listing', 'empty', 'failure']) {
      test(
        'a newer recording refresh wins over Sports Retry ($outcome)',
        () async {
          const sports = GuideFilter.sports;
          stubNumberedChannels(2);
          when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
          final vm = await loadFilter(sports);
          expect(vm.programsForChannel('c1').single.id, 'p-c1');

          when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
            'Items': [_program('still-airing', 'c0', isSports: true)],
            'FailedChannelIds': ['c1'],
          });
          await vm.recordingChanged();
          expect(vm.hasFailedCategoryListings, isTrue);

          clearInteractions(liveTv);
          final held = pendingGuide(sports);
          final retry = vm.retryFailedCategoryListings();
          await pumpEventQueue();
          expect(
            verify(() => _guide(liveTv, category: sports, captureChannelIds: true)).captured,
            [['c1', 'c0']],
          );

          when(() => _guide(liveTv, category: sports)).thenAnswer((_) async => {
            'Items': [
              _program('still-airing', 'c0', isSports: true),
              if (outcome == 'listing') _program('recovered', 'c1', isSports: true),
            ],
            if (outcome == 'failure') 'FailedChannelIds': ['c1'],
          });
          await vm.reloadIfRecordingsChanged();
          final expected = switch (outcome) {
            'listing' => ['recovered'],
            'failure' => ['p-c1'],
            _ => <String>[],
          };
          expect(vm.programsForChannel('c1').map((program) => program.id), expected);
          held.complete({
            'Items': [if (outcome == 'empty') _program('old', 'c1', isSports: true)],
          });
          await retry;

          expect(vm.programsForChannel('c1').map((program) => program.id), expected);
          expect(vm.hasFailedCategoryListings, outcome == 'failure');
        },
      );
    }

    test('targeted focus retries a failed category channel and skips known nonmatches', () async {
      stubNumberedChannels(3);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((_) async => {
        'Items': [_program('p0', 'c0', isSports: true)],
        'FailedChannelIds': ['c1'],
      });
      final vm = await loadFilter(GuideFilter.sports);
      expect(vm.hasFailedCategoryListings, isTrue);

      final requested = <List<String>>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
        requested.add(_requestedIds(inv));
        return {'Items': [_program('recovered', 'c1', isSports: true)]};
      });
      expect(await vm.ensureCategoryChannel('c2'), isFalse);
      expect(await vm.ensureCategoryChannel('c1'), isTrue);
      expect(requested, [['c1']]);
      expect(vm.surfingChannels.map((c) => c.id), ['c0', 'c1']);
      expect(vm.hasFailedCategoryListings, isFalse);
    });

    test('paging past a recovered station keeps its new listings', () async {
      stubNumberedChannels(251);
      var failLast = false;
      var requestsForLast = 0;
      DateTime? retryWindow;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
        if (_requestedIds(inv).contains('c250')) {
          requestsForLast++;
          if (failLast) return {'Items': [], 'FailedChannelIds': ['c250']};
          final start = inv.namedArguments[#startDate] as DateTime;
          if (start == retryWindow) {
            return {'Items': [_program('recovered-c250', 'c250', start: start, isSports: true)]};
          }
        }
        return _serverFiltered((_) => true)(inv);
      });
      final vm = await loadFilter(GuideFilter.sports);
      expect(await vm.ensureCategoryChannel('c250'), isTrue);
      failLast = true;
      final next = vm.windowEnd;
      expect(await vm.setWindowStart(next), isTrue);
      expect(vm.hasFailedCategoryListings, isTrue);
      failLast = false;
      retryWindow = next;
      await vm.retryFailedCategoryListings();
      final recovered = vm.programsForChannel('c250').single;
      expect(recovered.id, 'recovered-c250');
      expect(recovered.startDate, next);
      final countAfterRecovery = requestsForLast;
      await vm.loadMorePrograms();
      expect(vm.hasMorePrograms, isFalse);
      expect(requestsForLast, countAfterRecovery);
      expect(vm.programsForChannel('c250').single.id, recovered.id);
      expect(vm.programsForChannel('c250').single.startDate, next);
    });
    test('Sports time paging refreshes the surfing lineup while a search narrows the display', () async {
      const sports = GuideFilter.sports;
      final start = DateTime.utc(2026, 9, 11, 10);
      _stubChannels(liveTv, [
        {..._channel('fox', number: '1'), 'Name': 'FOX'},
        {..._channel('espn', number: '2'), 'Name': 'ESPN'},
      ]);
      when(() => _guide(liveTv, category: sports)).thenAnswer((call) async => {
        'Items': [
          if (_requestedIds(call).contains('fox')) _program('early-fox', 'fox', start: start, isSports: true),
        ],
      });
      final vm = await loadFilter(sports, start: start);
      vm.setChannelQuery('FOX');
      await pumpEventQueue();
      expect(vm.surfingChannels.map((channel) => channel.id), ['fox']);

      final target = vm.windowEnd;
      final requests = <List<String>>[];
      when(() => _guide(liveTv, category: sports, start: target)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        requests.add(ids);
        return {
          'Items': [
            for (final id in ids) _program('late-$id', id, start: target, isSports: true),
          ],
        };
      });
      expect(await vm.setWindowStart(target), isTrue);

      expect(vm.filteredChannels.map((channel) => channel.id), ['fox']);
      expect(vm.surfingChannels.map((channel) => channel.id), ['fox', 'espn']);
      expect(requests, [['fox'], ['espn']]);
    });

    test('a successful time move during the first Sports search keeps its surfing lineup', () async {
      const sports = GuideFilter.sports;
      _stubChannels(liveTv, [
        _channel('FOX', number: '1'),
        for (var i = 2; i <= 200; i++) _channel('c$i', number: '$i'),
        _channel('ESPN', number: '201'),
      ]);
      final vm = await loadFilter(GuideFilter.all, start: DateTime.utc(2026, 9, 11, 10));
      final target = vm.windowEnd;
      final opening = Completer<void>();
      final requests = <List<String>>[];
      when(() => _guide(liveTv, category: sports)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        final from = call.namedArguments[#startDate] as DateTime;
        if (from == target) {
          requests.add(ids);
        } else {
          await opening.future;
        }
        return {'Items': [
          for (final id in ids)
            if (id == 'FOX' || id == 'ESPN') _program('sports-$id', id, start: from, isSports: true),
        ]};
      });

      vm.setFilter(sports);
      await pumpEventQueue();
      verify(() => _guide(liveTv, category: sports, start: vm.windowStart)).called(1);
      vm.setChannelQuery('FOX');
      final moved = await vm.setWindowStart(target, paging: true);
      opening.complete();
      await pumpEventQueue();

      expect(moved, isTrue);
      expect(vm.windowStart, target);
      expect(vm.filteredChannels.single.id, 'FOX');
      expect(vm.surfingChannels.map((channel) => channel.id), ['FOX', 'ESPN']);
      expect(requests.expand((ids) => ids), contains('ESPN'));
      expect(vm.programsForChannel('ESPN').single.startDate.isAtSameMomentAs(target), isTrue);
    });

    test('search during the first Sports request keeps the playback lineup', () async {
      _stubChannels(liveTv, [
        _channel('FOX', number: '1'),
        _channel('ESPN', number: '2'),
        _channel('News', number: '3'),
      ]);
      final vm = await loadFilter(GuideFilter.all);
      final pending = Completer<void>();
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
        await pending.future;
        return _serverFiltered((id) => id != 'News')(inv);
      });

      vm.setFilter(GuideFilter.sports);
      await pumpEventQueue();
      vm.setChannelQuery('ES');
      vm.setChannelQuery('FOX');
      pending.complete();
      await pumpEventQueue();

      expect(vm.filteredChannels.single.id, 'FOX');
      expect(vm.surfingChannels.map((c) => c.id), ['FOX', 'ESPN']);
      verify(() => _guide(liveTv, category: GuideFilter.sports)).called(1);
    });

    test('a search beyond the first Sports page keeps that page for surfing', () async {
      stubNumberedChannels(201);
      final vm = await loadFilter(GuideFilter.all);
      when(() => _guide(liveTv, category: GuideFilter.sports))
          .thenAnswer(_serverFiltered((_) => true));

      vm.setChannelQuery('c200');
      vm.setFilter(GuideFilter.sports);
      await pumpEventQueue();

      expect(vm.filteredChannels.single.id, 'c200');
      expect(vm.surfingChannels.map((c) => c.id), [for (var i = 0; i <= 200; i++) 'c$i']);
    });

    for (final (query, cancelMove) in [
      ('c200', false), ('c200', true), ('c0', false), ('c0', true), ('', true),
    ]) {
      final search = query.isEmpty ? 'without a search' : 'with a search for $query';
      test('opening Sports keeps both stations $search (canceled move: $cancelMove)', () async {
        const sports = GuideFilter.sports;
        stubNumberedChannels(201);
        final vm = await loadFilter(GuideFilter.all);
        final next = vm.windowEnd;
        final opening = Completer<Map<String, dynamic>>();
        final target = Completer<Map<String, dynamic>>();
        final requests = <List<String>>[];
        when(() => _guide(liveTv, category: sports)).thenAnswer((call) {
          final ids = _requestedIds(call);
          if (call.namedArguments[#startDate] == next) return target.future;
          requests.add(ids);
          if (ids.contains('c0')) return opening.future;
          return _serverFiltered((id) => id == 'c200')(call);
        });

        vm.setFilter(sports);
        await pumpEventQueue();
        expect(requests.single, [for (var i = 0; i < 200; i++) 'c$i']);
        vm.setChannelQuery(query);
        final move = cancelMove ? vm.setWindowStart(next, paging: true) : null;
        opening.complete({'Items': [_program('early', 'c0', isSports: true)]});
        await pumpEventQueue();
        if (move != null) {
          verify(() => _guide(liveTv, category: sports, start: next)).called(1);
          expect(requests, hasLength(1));
          vm.cancelPendingPage();
          target.complete({'Items': []});
          expect(await move, isFalse);
          await pumpEventQueue();
        }

        expect(requests.last, ['c200']);
        expect(vm.filteredChannels.map((channel) => channel.id),
            query.isEmpty ? ['c0', 'c200'] : [query]);
        expect(vm.surfingChannels.map((channel) => channel.id), ['c0', 'c200']);
      });
    }

    test('search keeps category stations for surfing until their listings change', () async {
      stubNumberedChannels(3);
      final vm = await loadFilter(GuideFilter.all);
      final next = vm.windowEnd;
      final following = next.add(vm.guideWindow);
      final offSearchWindows = <(DateTime, DateTime)>{};
      when(() => _guide(liveTv, category: GuideFilter.sports))
          .thenAnswer((call) async {
        final from = call.namedArguments[#startDate] as DateTime;
        final to = call.namedArguments[#endDate] as DateTime;
        final ids = _requestedIds(call);
        if (ids.contains('c0')) offSearchWindows.add((from, to));
        return {'Items': [
          for (final id in ids)
            if (id == 'c1' || (id == 'c0' && from.isBefore(following)))
              _program('p-$id', id, start: from, isSports: true),
        ]};
      });
      vm.setFilter(GuideFilter.sports);
      await pumpEventQueue();
      vm.setChannelQuery('c1');
      await pumpEventQueue();
      expect(vm.filteredChannels.single.id, 'c1');
      expect(vm.surfingChannels.map((c) => c.id), ['c0', 'c1']);
      expect(vm.programsHighWater, 1);
      offSearchWindows.clear();
      expect(await vm.setWindowStart(next), isTrue);
      expect(vm.windowStart, next);
      expect(offSearchWindows, {(next, following)});
      expect(vm.surfingChannels.map((c) => c.id), ['c0', 'c1']);
      offSearchWindows.clear();
      expect(await vm.setWindowStart(following), isTrue);
      expect(vm.windowStart, following);
      expect(offSearchWindows, {(following, following.add(vm.guideWindow))});
      expect(vm.surfingChannels.single.id, 'c1');
    });

    final changes = <String, void Function(LiveTvGuideViewModel)>{
      'search': (vm) => vm.setChannelQuery('c1'),
      'sort': (vm) => vm.setSortBy(ChannelSortBy.name),
      'filter': (vm) => vm.setFilter(GuideFilter.favorites),
      'Guide exit': (vm) => vm.resetWindowOnExit(),
      'full reload': (vm) => unawaited(vm.load()),
    };
    for (final change in changes.entries) {
      test('a ${change.key} change releases a resize waiting for the cancelled page', () async {
        stubNumberedChannels(3);
        final vm = await loadFilter(GuideFilter.all);
        final held = pendingGuide(GuideFilter.all);
        final page = vm.setWindowStart(vm.windowEnd, paging: true);
        await pumpEventQueue();
        final width = vm.guideWindow + const Duration(hours: 1);
        var resized = false;
        final resize = vm.setWindow(width).then((_) => resized = true);
        expect(vm.pendingWindowResult, isNotNull);
        expect(vm.guideWindow, isNot(width));
        when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': []});
        change.value(vm);
        await pumpEventQueue();
        final widthBeforeOldReply = vm.guideWindow;
        final settledBeforeOldReply = resized;
        held.complete({'Items': []});
        expect(await page, isFalse);
        await resize;
        expect(widthBeforeOldReply, width);
        expect(settledBeforeOldReply, isTrue);
      });
    }

    test('search removes a stale Sports match when the failed station returns no listings', () async {
      stubNumberedChannels(2);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(GuideFilter.sports);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((_) async => {
        'Items': [_program('sport-c1', 'c1', isSports: true)],
        'FailedChannelIds': ['c0'],
      });
      await vm.recordingChanged();
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(vm.filteredChannels.map((c) => c.id), ['c0', 'c1']);

      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(_serverFiltered((_) => false));
      vm.setChannelQuery('c0');
      await pumpEventQueue();
      expect(vm.hasFailedCategoryListings, isFalse);
      expect(vm.filteredChannels, isEmpty);
      expect(vm.surfingChannels.single.id, 'c1');
    });

    test('clearing a category search restores Retry for an off-page failure', () async {
      stubNumberedChannels(600);
      var malformed = false;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
        if (malformed) {
          malformed = false;
          throw const FormatException('Bad recording response');
        }
        final ids = _requestedIds(inv);
        return {
          'Items': [for (final id in ids) if (id != 'c599') _program('p-$id', id, isSports: true)],
          if (ids.contains('c599')) 'FailedChannelIds': ['c599'],
        };
      });
      final vm = await loadFilter(GuideFilter.sports);
      vm.setChannelQuery('c599');
      await pumpEventQueue();
      expect(vm.hasFailedCategoryListings, isTrue);
      vm.setChannelQuery('c1');
      await pumpEventQueue();
      expect(vm.hasFailedCategoryListings, isFalse);
      expect(await vm.setWindowStart(vm.windowEnd), isTrue);
      malformed = true;
      await vm.recordingChanged();
      vm.setChannelQuery('');
      await pumpEventQueue();
      expect(vm.hasFailedCategoryListings, isTrue);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((_) async => {'Items': []});
      await vm.retryFailedCategoryListings();
      expect(vm.hasFailedCategoryListings, isFalse);
    });

    for (final reload in [false, true]) {
      test('a viewer change during a category request reloads the guide on return (reload=$reload)', () async {
        stubNumberedChannels(1);
        final start = DateTime.now().add(const Duration(hours: 1));
        final vm = await loadFilter(GuideFilter.all, start: start);
        final stale = pendingGuide(GuideFilter.kids);
        vm.setFilter(GuideFilter.kids);
        await pumpEventQueue();
        expect(vm.state, GuideState.loading);
        final loading = reload ? vm.load(windowStart: start) : null;
        await pumpEventQueue();
        userDataSync.reset();
        stale.complete({'Items': [_program('old', 'c0', isKids: true)]});
        await loading;
        await pumpEventQueue();
        expect(vm.filteredChannels, isEmpty);
        expect(vm.state, GuideState.ready);
        expect(vm.hasMorePrograms, isTrue);
        clearInteractions(liveTv);
        when(() => _guide(liveTv, category: GuideFilter.kids))
            .thenAnswer((_) async => {'Items': [_program('fresh', 'c0', isKids: true)]});
        await vm.reloadIfStale(windowStart: start);
        verify(() => _channelsRequest(liveTv)).called(1);
        expect(vm.filter, GuideFilter.kids);
        expect(vm.programsForChannel('c0').single.id, 'fresh');
      });
    }

    void stubSportsRetry(Map<String, dynamic> Function() retry, {bool hasListings = true}) {
      stubNumberedChannels(3);
      when(() => _guide(liveTv, category: GuideFilter.sports))
          .thenAnswer((inv) async {
        if (_requestedIds(inv).length == 1) {
          expect(_requestedIds(inv), ['c1']);
          return retry();
        }
        return {
          'Items': [if (hasListings) _program('sport-c0', 'c0', isSports: true)],
          'FailedChannelIds': ['c1'],
        };
      });
    }

    test('a malformed targeted retry with no listings still reports a guide error', () async {
      stubSportsRetry(() => throw const FormatException('Invalid EPG grid'), hasListings: false);

      final vm = await loadFilter(GuideFilter.sports);

      expect(vm.state, GuideState.error);
      expect(vm.error, isA<FormatException>());
    });

    test('a malformed Sports search keeps the failed station available for Retry', () async {
      const sports = GuideFilter.sports;
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(sports);
      expect(vm.surfingChannels.first.id, 'c0');
      expect(vm.hasMorePrograms, isTrue);
      final attempted = <List<String>>[];
      when(() => _guide(liveTv, category: sports)).thenAnswer((call) async {
        attempted.add(_requestedIds(call));
        throw const FormatException('Invalid EPG grid');
      });
      vm.setChannelQuery('c200');
      await pumpEventQueue();

      expect(attempted, isNotEmpty);
      expect(attempted, everyElement(['c200']));
      expect(vm.state, GuideState.ready);
      expect(vm.surfingChannels.first.id, 'c0');
      expect(vm.hasFailedCategoryListings, isTrue);
      when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
      await vm.retryFailedCategoryListings();
      expect(vm.filteredChannels.single.id, 'c200');
    });

    test('Sports Retry recovers a later station when the first batch is malformed', () async {
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async =>
          {'Items': [], 'FailedChannelIds': _requestedIds(inv)});
      final vm = await loadFilter(GuideFilter.sports);
      expect(vm.filteredChannels, isEmpty);
      expect(vm.hasFailedCategoryListings, isTrue);

      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        if (ids.contains('c0')) throw const FormatException('Invalid EPG grid');
        return {'Items': [for (final id in ids) _program('p-$id', id, isSports: true)]};
      });
      await vm.retryFailedCategoryListings();
      expect(vm.filteredChannels.map((channel) => channel.id), ['c200']);
      expect(vm.hasFailedCategoryListings, isTrue);
    });

    final retryFailures = <String, Map<String, dynamic> Function()>{
      'timeout': () => throw TimeoutException('Plex grid temporarily unavailable'),
      'malformed grid': () => throw const FormatException('Invalid EPG grid'),
      'invalid JSON': () => throw DioException(
        requestOptions: RequestOptions(path: '/guide'),
        error: const FormatException('Invalid JSON'),
      ),
      'malformed Items': () => {'Items': 'invalid'},
      'missing station': () => {'Items': [], 'FailedChannelIds': ['c1']},
    };
    for (final failure in retryFailures.entries) {
      test('a targeted retry with ${failure.key} keeps healthy category programs', () async {
        stubSportsRetry(failure.value);
        final vm = await loadFilter(GuideFilter.sports);

        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.map((channel) => channel.id), ['c0']);
        expect(vm.hasFailedCategoryListings, isTrue);
        expect(vm.hasMorePrograms, isFalse);
        final requests = verify(() => _guide(liveTv, category: GuideFilter.sports, captureChannelIds: true)).captured;
        expect(requests, [['c0', 'c1', 'c2'], ['c1']]);
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((_) async => {
          'Items': [
            _program('updated-c0', 'c0', isSports: true),
            _program('sport-c1', 'c1', isSports: true),
          ],
        });
        if (failure.key == 'missing station') {
          vm.setFilter(GuideFilter.sports); // Choosing Sports again also retries its missing listings.
          await pumpEventQueue();
        } else {
          await vm.retryFailedCategoryListings();
        }
        expect(verify(() => _guide(liveTv, category: GuideFilter.sports, captureChannelIds: true)).captured,
            [['c1', 'c0']]);
        expect(vm.filteredChannels.map((channel) => channel.id), ['c0', 'c1']);
        expect(vm.programsForChannel('c0').single.id, 'updated-c0');
        expect(vm.hasFailedCategoryListings, isFalse);
      });
    }

    for (final firstAvailable in [false, true]) {
      test('Retry fills gaps in a Sports guide during a tuner outage (first batch available=$firstAvailable)', () async {
        stubNumberedChannels(600);
        final offline = {if (!firstAvailable) 'c0', 'c200', 'c400'};
        final requests = <String>[];
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
          final ids = _requestedIds(inv);
          final station = ids.first;
          requests.add(station);
          if (offline.contains(station)) throw TimeoutException('tuner offline');
          return {'Items': [
            for (final id in ['c0', 'c200', 'c400'])
              if (ids.contains(id)) _program('p-$id', id, isSports: true),
          ]};
        });
        final vm = await loadFilter(GuideFilter.sports);
        expect(vm.filteredChannels.map((c) => c.id), firstAvailable ? ['c0'] : isEmpty);
        if (!firstAvailable) expect(requests, ['c0', 'c0']);
        expect(vm.hasFailedCategoryListings, isTrue);
        offline.removeAll(['c200', 'c400']);
        await vm.retryFailedCategoryListings();
        expect(vm.filteredChannels.map((c) => c.id), firstAvailable ? ['c0', 'c200', 'c400'] : ['c200', 'c400']);
        expect(vm.hasFailedCategoryListings, !firstAvailable);
        offline.clear();
        await vm.retryFailedCategoryListings();
        expect(vm.filteredChannels.map((c) => c.id), ['c0', 'c200', 'c400']);
        expect(vm.hasFailedCategoryListings, isFalse);
      });
    }

    test('a category chip walks the lineup in flagged batches', () async {
      stubNumberedChannels(120);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (inv) async => {
          'Items': [
            for (final id in _requestedIds(inv))
              if (const {'c110', 'c7', 'c60'}.contains(id))
                _program('p-$id', id, isSports: true),
            _program('p4', 'c8', isKids: true),
          ],
        },
      );

      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      expect(vm.programsHighWater, 50);

      vm.setFilter(GuideFilter.sports);
      expect(vm.state, GuideState.loading);
      await Future<void>.delayed(Duration.zero);
      expect(vm.state, GuideState.ready);

      final captured = verify(
        () => _guide(
          liveTv,
          category: GuideFilter.sports,
          captureChannelIds: true,
        ),
      ).captured;
      expect((captured.single as List).length, 120);
      expect(vm.filteredChannels.map((c) => c.id), ['c7', 'c60', 'c110']);
      expect(vm.hasProgramsFor('c110'), isTrue);
      expect(vm.programsForChannel('c110').single.id, 'p-c110');
      expect(vm.programsHighWater, 3);
      expect(vm.hasMorePrograms, isFalse);
    });

    test('sorting during a category search finishes the replacement request', () async {
      stubNumberedChannels(201);
      when(() => _guide(liveTv, category: GuideFilter.sports))
          .thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(GuideFilter.sports);
      final search = pendingGuide(GuideFilter.sports);
      clearInteractions(liveTv);
      vm.setChannelQuery('c200');
      expect(vm.state, GuideState.loading);
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, category: GuideFilter.sports, captureChannelIds: true)).captured, [['c200']]);

      final sorted = pendingGuide(GuideFilter.sports);
      vm.setSortBy(ChannelSortBy.name);
      sorted.complete({'Items': [_program('sorted', 'c200', isSports: true)]});
      await pumpEventQueue();
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.map((c) => c.id), ['c200']);
      search.complete({'Items': []});
      await pumpEventQueue();
      expect(vm.programsForChannel('c200').single.id, 'sorted');
    });

    test('scrolling a category pulls the next batch of channels', () async {
      stubNumberedChannels(500);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        _serverFiltered((id) => int.parse(id.substring(1)) % 10 == 0),
      );

      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      vm.setFilter(GuideFilter.sports);
      await Future<void>.delayed(Duration.zero);

      expect(vm.filteredChannels.length, 40);
      expect(vm.filteredChannels.first.id, 'c0');
      expect(vm.filteredChannels.last.id, 'c390');
      expect(vm.programsHighWater, 40);
      expect(vm.hasMorePrograms, isTrue);

      await vm.loadMorePrograms();
      expect(vm.filteredChannels.length, 50);
      expect(vm.filteredChannels.last.id, 'c490');
      expect(vm.hasMorePrograms, isFalse);
      await vm.loadMorePrograms();
      expect(vm.filteredChannels.length, 50);
      verify(() => _guide(liveTv, category: GuideFilter.sports)).called(3);
    });

    test(
      're-sorting keeps category rows and requests only unseen channels',
      () async {
        stubNumberedChannels(500);
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
          _serverFiltered((id) => int.parse(id.substring(1)) % 10 == 0),
        );

        final vm = LiveTvGuideViewModel(client);
        await vm.load();
        vm.setFilter(GuideFilter.sports);
        await Future<void>.delayed(Duration.zero);
        expect(vm.filteredChannels.length, 40);
        clearInteractions(liveTv);

        vm.setSortBy(ChannelSortBy.name);
        await Future<void>.delayed(Duration.zero);

        expect(vm.filteredChannels.length, 50);
        expect(vm.filteredChannels.first.name, 'Ch c0');
        expect(vm.hasMorePrograms, isFalse);
        final captured = verify(
          () => _guide(
            liveTv,
            category: GuideFilter.sports,
            captureChannelIds: true,
          ),
        ).captured;
        final requested = captured.expand((ids) => ids as List<String>).toSet();
        expect(requested.length, 100);
        expect(
          requested.every((id) => int.parse(id.substring(1)) >= 400),
          isTrue,
        );
      },
    );

    test('a sparse category keeps walking until it finds rows', () async {
      stubNumberedChannels(1000);
      when(() => _guide(liveTv, category: GuideFilter.sports))
          .thenAnswer(_serverFiltered((id) => id == 'c999'));

      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      vm.setFilter(GuideFilter.sports);
      await Future<void>.delayed(Duration.zero);

      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.map((c) => c.id), ['c999']);
      expect(vm.hasMorePrograms, isFalse);
      verify(() => _guide(liveTv, category: GuideFilter.sports)).called(5);
    });

    test('premiere has no server flag, so it matches client-side', () async {
      stubNumberedChannels(120);
      when(() => _guide(liveTv, category: GuideFilter.premiere)).thenAnswer(
        (inv) async => {
          'Items': [
            for (final id in _requestedIds(inv))
              _program('p-$id', id, isPremiere: id == 'c100'),
          ],
        },
      );

      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      vm.setFilter(GuideFilter.premiere);
      await Future<void>.delayed(Duration.zero);

      expect(vm.filteredChannels.map((c) => c.id), ['c100']);
      expect(vm.programsForChannel('c100').single.id, 'p-c100');
      expect(vm.hasMorePrograms, isFalse);
    });

    test('a Premiere window move stops after two consecutive timeouts', () async {
      stubNumberedChannels(500);
      when(() => _guide(liveTv, category: GuideFilter.premiere)).thenAnswer((inv) async => {
        'Items': [
          for (final id in ['c498', 'c499'])
            if (_requestedIds(inv).contains(id)) _program('old', id, isPremiere: true),
        ],
      });
      final vm = await loadFilter(GuideFilter.premiere);
      final from = vm.windowStart;
      final next = from.add(const Duration(hours: 3));
      final attempts = <String>[];
      var firstBatchHealthy = false;
      when(() => _guide(liveTv, category: GuideFilter.premiere)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        attempts.add(ids.first);
        if (firstBatchHealthy && ids.contains('c0')) {
          return {'Items': [_program('new', 'c0', start: next, isPremiere: true)]};
        }
        throw TimeoutException('guide unavailable');
      });
      expect(await vm.setWindowStart(next), isFalse);
      expect(attempts, ['c0', 'c50']);
      expect(vm.windowStart, from);
      expect(vm.programsForChannel('c499').single.id, 'old');

      attempts.clear();
      firstBatchHealthy = true;
      expect(await vm.setWindowStart(next), isTrue);
      expect(attempts, ['c0', 'c50', 'c100']);
      expect(vm.programsForChannel('c0').single.id, 'new');
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(vm.hasMorePrograms, isTrue);

      final requested = <String>[];
      when(() => _guide(liveTv, category: GuideFilter.premiere)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        requested.addAll(ids);
        return {'Items': [
          if (ids.contains('c499')) _program('recovered', 'c499', start: next, isPremiere: true),
        ]};
      });
      expect(await vm.ensureCategoryChannel('c498'), isFalse);
      expect(requested, ['c498']); // The server confirmed there are no premieres here.
      await vm.loadMorePrograms();
      expect(vm.programsForChannel('c499').single.id, 'recovered');

      requested.clear();
      await vm.retryFailedCategoryListings();
      expect(requested, contains('c50'));
      expect(requested, isNot(contains('c498')));
      expect(requested, contains('c499')); // This row is already visible.
    });

    test('switching chips drops a stale in-flight category response', () async {
      _stubChannels(liveTv, List.generate(10, (i) => _channel('c$i')));
      final sports = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv, category: GuideFilter.sports))
          .thenAnswer((_) => sports.future);
      when(() => _guide(liveTv, category: GuideFilter.kids)).thenAnswer(
        (_) async => {
          'Items': [_program('k1', 'c3', isKids: true)],
        },
      );

      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      vm.setFilter(GuideFilter.sports);
      vm.setFilter(GuideFilter.kids);
      await Future<void>.delayed(Duration.zero);
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.map((c) => c.id), ['c3']);

      sports.complete({
        'Items': [_program('s1', 'c1', isSports: true)],
      });
      await Future<void>.delayed(Duration.zero);
      expect(vm.filter, GuideFilter.kids);
      expect(vm.filteredChannels.map((c) => c.id), ['c3']);
    });

    test('backing out of a pending category returns to All', () async {
      _stubChannels(liveTv, List.generate(10, (i) => _channel('c$i')));
      final sports = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv, category: GuideFilter.sports))
          .thenAnswer((_) => sports.future);

      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      vm.setFilter(GuideFilter.sports);
      expect(vm.state, GuideState.loading);
      vm.setFilter(GuideFilter.all);
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.length, 10);

      sports.complete({'Items': <dynamic>[]});
      await Future<void>.delayed(Duration.zero);
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.length, 10);
    });

    test('paging the Sports guide keeps the old listings until Retry loads the next window', () async {
      final start = DateTime.utc(2026, 9, 11, 10);
      final next = start.add(const Duration(hours: 3));
      stubNumberedChannels(2);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
          (_) async => {'Items': [_program('old', 'c1', start: start, isSports: true)]});
      final vm = await loadFilter(GuideFilter.sports, start: start);
      final oldEnd = vm.windowEnd;
      final oldDate = vm.guideDate;
      final changes = <DateTime>[];
      vm.addListener(() => changes.add(vm.windowStart));
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenThrow(Exception('offline'));
      await expectLater(vm.setWindowStart(next), throwsException);
      expect(vm.windowStart, start);
      expect(vm.windowEnd, oldEnd);
      expect(vm.guideDate, oldDate);
      expect(vm.atLivePosition, isTrue);
      expect(vm.filteredChannels.single.id, 'c1');
      expect(vm.programsForChannel('c1').single.id, 'old');
      expect(changes, isEmpty);

      when(() => _guide(liveTv, category: GuideFilter.sports, start: next))
          .thenAnswer((_) async => {'Items': []});
      expect(await vm.setWindowStart(next), isTrue);
      expect(changes, [next]);
      expect(vm.windowEnd, next.add(vm.guideWindow));
      expect(vm.atLivePosition, isFalse);
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels, isEmpty);
    });

    test('shifting the window re-fetches the active category', () async {
      _stubChannels(liveTv, List.generate(10, (i) => _channel('c$i')));
      when(() => _guide(liveTv, category: GuideFilter.kids)).thenAnswer(
        (_) async => {
          'Items': [_program('k1', 'c5', isKids: true)],
        },
      );

      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      await vm.load();
      vm.setFilter(GuideFilter.kids);
      await Future<void>.delayed(Duration.zero);
      expect(vm.programsForChannel('c5').single.id, 'k1');
      const shift = Duration(hours: 3);
      final expectedStart = vm.windowStart.add(shift);
      when(() => _guide(liveTv, category: GuideFilter.kids, start: expectedStart))
          .thenAnswer((_) async => {'Items': [_program('k2', 'c5', start: expectedStart, isKids: true)]});
      expect(await vm.shiftWindow(shift), isTrue);

      verify(() => _guide(liveTv, category: GuideFilter.kids)).called(2);
      final secondListing = vm.programsForChannel('c5').single;
      expect(secondListing.id, 'k2');
      expect(secondListing.startDate, expectedStart);
      expect(vm.filteredChannels.map((c) => c.id), ['c5']);
    });
  });

  group('recording changes refresh the loaded rows in place', () {
    Map<String, dynamic> recorded(Map<String, dynamic> program) => {
      ...program,
      'TimerId': 'timer-1',
    };

    for (final external in [false, true]) {
      test('a recording made ${external ? 'elsewhere' : 'in the guide'} updates its badge without hiding listings', () async {
        stubNumberedChannels(1);
        final program = _program('p0', 'c0');
        var scheduled = false;
        when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': [scheduled ? recorded(program) : program]});
        final vm = await loadFilter(GuideFilter.all);
        expect(vm.programsForChannel('c0').single.hasTimer, isFalse);
        clearInteractions(liveTv);
        await vm.reloadIfRecordingsChanged();
        verifyNever(() => _guide(liveTv));

        final states = <GuideState>[];
        vm.addListener(() => states.add(vm.state));
        final revision = liveTvRecordingRevision.value;
        scheduled = true;
        if (external) {
          notifyLiveTvRecordingsChanged();
          await vm.reloadIfRecordingsChanged();
        } else {
          await vm.recordingChanged();
        }
        expect(liveTvRecordingRevision.value, revision + 1);
        expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
        expect(states, isNot(contains(GuideState.loading)));
        clearInteractions(liveTv);
        await vm.reloadIfRecordingsChanged();
        verifyNever(() => _guide(liveTv));
      });
    }

    for (final filter in [GuideFilter.all, GuideFilter.sports]) {
      test('an obsolete ${filter.name} recording error leaves a newer All time change running', () async {
        stubNumberedChannels(1);
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(_serverFiltered((_) => true));
        final vm = await loadFilter(filter);
        final previous = pendingGuide(filter);
        final recording = vm.recordingChanged();
        await pumpEventQueue();
        vm.setFilter(GuideFilter.all);
        await pumpEventQueue();
        final next = vm.windowEnd;
        final page = pendingGuide(GuideFilter.all);
        final moving = vm.setWindowStart(next);
        await pumpEventQueue();
        previous.completeError(const FormatException('Bad recording listing'));
        await pumpEventQueue();
        page.complete({'Items': [_program('next', 'c0', start: next)]});
        await recording;
        expect(await moving, isTrue);
        expect(vm.windowStart, next);
        expect(vm.programsForChannel('c0').single.id, 'next');
      });
    }

    final deniedRequest = RequestOptions();
    final denied = DioException(requestOptions: deniedRequest,
        response: Response(requestOptions: deniedRequest, statusCode: 403));

    for (final filter in [GuideFilter.all, GuideFilter.sports]) {
      test('an old recording denial leaves a newer time move running in ${filter.name}', () async {
        stubNumberedChannels(1);
        final sports = filter == GuideFilter.sports;
        if (sports) {
          when(() => _guide(liveTv, category: filter)).thenAnswer(_serverFiltered((_) => true));
        }
        final vm = await loadFilter(filter);
        clearInteractions(liveTv);
        final originalRequest = pendingGuide(filter);
        final recording = vm.recordingChanged();
        await pumpEventQueue();
        expect(
          verify(() => _guide(liveTv, category: filter, start: vm.windowStart,
              captureChannelIds: true)).captured,
          [['c0']],
        );
        final next = vm.windowEnd;
        final page = pendingGuide(filter);
        final move = vm.setWindowStart(next);
        await pumpEventQueue();
        originalRequest.completeError(denied);
        await recording;
        page.complete({'Items': [_program('next', 'c0', start: next, isSports: sports)]});
        expect(await move, isTrue);
        expect(vm.windowStart, next);
        expect(vm.listingsAccessDenied, isFalse);
      });
    }

    Future<void> finishRecording(LiveTvGuideViewModel vm, GuideFilter category,
        Completer<Map<String, dynamic>> stale, Future<void> earlier, {bool staleSuccess = false}) async {
      final reply = pendingGuide(category);
      final states = <GuideState>[];
      vm.addListener(() => states.add(vm.state));
      final recording = vm.recordingChanged();
      await pumpEventQueue();
      if (!staleSuccess) {
        stale.completeError(denied);
        await pumpEventQueue();
        expect(vm.listingsAccessDenied, isFalse);
        expect(vm.programsForChannel('c0'), isNotEmpty);
      }
      final row = _program('show', 'c0', isKids: category == GuideFilter.kids, isSports: category == GuideFilter.sports);
      reply.complete({'Items': [recorded(row)]});
      await recording;
      if (staleSuccess) stale.complete({'Items': [row]});
      await earlier;
      expect(states, isNot(contains(GuideState.loading)));
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.map((c) => c.id), ['c0']);
      expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
    }

    for (final action in ['recording', 'window', 'retry', 'late retry']) {
      test('a recording change wins over an earlier $action request', () async {
        const kids = GuideFilter.kids;
        stubNumberedChannels(1);
        when(() => _guide(liveTv, category: kids)).thenAnswer(
            (_) async => {'Items': [_program('show', 'c0', isKids: true)]});
        final vm = await loadFilter(kids);
        final retry = action.endsWith('retry');
        if (retry) {
          when(() => _guide(liveTv, category: kids)).thenAnswer(
              (_) async => {'Items': [], 'FailedChannelIds': ['c0']});
          await vm.recordingChanged();
          expect(vm.hasFailedCategoryListings, isTrue);
        }
        final stale = pendingGuide(kids);
        final targetWindow = vm.windowEnd;
        if (retry) clearInteractions(liveTv);
        final earlier = retry ? vm.retryFailedCategoryListings() :
            action == 'window' ? vm.setWindowStart(targetWindow) : vm.recordingChanged();
        await pumpEventQueue();
        if (retry) {
          expect(verify(() => _guide(liveTv, category: kids, captureChannelIds: true)).captured,
              [['c0']]);
        } else if (action == 'window') {
          verify(() => _guide(liveTv, category: kids, start: targetWindow)).called(1);
          expect(vm.pendingWindowStart, targetWindow);
        }
        await finishRecording(vm, kids, stale, earlier.then((_) {}), staleSuccess: action == 'late retry');
      });
    }

    for (final lookup in ['page', 'page retry', 'single channel']) {
      test('a superseded $lookup denial leaves the newer recording badge visible', () async {
        const sports = GuideFilter.sports;
        stubNumberedChannels(201);
        when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((_) => true));
        final vm = await loadFilter(sports);
        final stale = Completer<Map<String, dynamic>>();
        var reads = 0;
        when(() => _guide(liveTv, category: sports)).thenAnswer((inv) async {
          if (++reads == 1 && lookup == 'page retry') return {'Items': [], 'FailedChannelIds': _requestedIds(inv)};
          return stale.future;
        });
        Future<void> browse() => lookup == 'single channel'
            ? expectLater(vm.ensureCategoryChannel('c200'), throwsA(same(denied))) : vm.loadMorePrograms();
        final earlier = browse();
        await pumpEventQueue();
        expect(reads, lookup == 'page retry' ? 2 : 1);
        await finishRecording(vm, sports, stale, earlier);
        expect(vm.hasMorePrograms, isTrue);
        when(() => _guide(liveTv, category: sports)).thenThrow(denied);
        await browse();
        expect(vm.listingsAccessDenied, isTrue);
      });
    }

    for (final (lookupFinishesFirst, lateDenial) in [(false, false), (true, false), (true, true)]) {
      test('same-window recording recovery keeps a newer Sports lookup (lookup first: $lookupFinishesFirst, denial: $lateDenial)', () async {
        const sports = GuideFilter.sports;
        stubNumberedChannels(201);
        when(() => _guide(liveTv, category: sports)).thenAnswer(_serverFiltered((id) => id != 'c200'));
        final vm = await loadFilter(sports);
        vm.setChannelQuery('c200');
        await pumpEventQueue();
        expect(vm.filteredChannels, isEmpty);

        final replacement = Completer<Map<String, dynamic>>();
        final stationReply = Completer<Map<String, dynamic>>();
        var refreshed = false;
        var replacing = false;
        when(() => _guide(liveTv, category: sports)).thenAnswer((call) async {
          final ids = _requestedIds(call);
          if (!refreshed) {
            refreshed = true;
            throw const FormatException('Invalid recording refresh');
          }
          if (!replacing) {
            expect(ids, ['c200']);
            replacing = true;
            return replacement.future;
          }
          if (ids.length == 1 && ids.single == 'c200') return stationReply.future;
          return {
            'Items': [for (final id in ids) _program('fresh-$id', id, isSports: true)],
          };
        });
        final recovery = vm.recordingChanged();
        await pumpEventQueue();
        expect(replacing, isTrue);
        expect(vm.state, GuideState.loading);
        final lookup = vm.ensureCategoryChannel('c200');

        final station = {'Items': [_program('fresh-c200', 'c200', isSports: true)]};
        if (lookupFinishesFirst) {
          stationReply.complete(station);
          expect(await lookup, isTrue);
        }
        if (lateDenial) {
          final request = RequestOptions();
          replacement.completeError(DioException(
            requestOptions: request,
            response: Response(requestOptions: request, statusCode: 403),
          ));
        } else {
          replacement.complete({'Items': []});
        }
        await recovery;
        if (!lookupFinishesFirst) {
          stationReply.complete(station);
          expect(await lookup, isTrue);
        }

        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.map((channel) => channel.id), ['c200']);
        expect(vm.programsForChannel('c200').single.id, 'fresh-c200');
      });
    }

    test('recording recovery refreshes the Sports surfing lineup behind a search', () async {
      stubNumberedChannels(4);
      when(() => _guide(liveTv, category: GuideFilter.sports))
          .thenAnswer(_serverFiltered((_) => true));
      final vm = await loadFilter(GuideFilter.sports);
      vm.setChannelQuery('c1');
      await pumpEventQueue();

      var failRefresh = true;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((inv) async {
        if (failRefresh) {
          failRefresh = false;
          throw const FormatException('Invalid recording refresh');
        }
        return {'Items': [
          for (final id in _requestedIds(inv))
            if (id != 'c2' && id != 'c3') recorded(_program('updated-$id', id, isSports: true)),
        ], 'FailedChannelIds': _requestedIds(inv).where((id) => id == 'c3').toList()};
      });
      await vm.recordingChanged();
      expect(vm.filteredChannels.single.id, 'c1');
      expect(vm.surfingChannels.map((c) => c.id), ['c0', 'c1', 'c3']);
      expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
      vm.setChannelQuery('');
      expect(vm.filteredChannels.map((c) => c.id), ['c0', 'c1', 'c3']);
      expect(vm.hasFailedCategoryListings, isTrue);
    });

    test('a recording refresh keeps cached shows and stops after two consecutive timeouts', () async {
      stubNumberedChannels(300);
      when(() => _guide(liveTv)).thenAnswer((inv) async => {
        'Items': [for (final id in _requestedIds(inv)) _program('old-$id', id)],
      });
      final vm = await loadFilter(GuideFilter.all);
      for (var page = 1; page < 6; page++) {
        await vm.loadMorePrograms();
      }
      expect(vm.programsHighWater, 300);
      var reads = 0;
      when(() => _guide(liveTv)).thenAnswer((inv) async {
        if (++reads != 2) throw TimeoutException('Listings unavailable');
        return {'Items': [for (final id in _requestedIds(inv)) _program('new-$id', id)]};
      });
      await vm.recordingChanged();
      expect(reads, 4);
      expect(vm.programsForChannel('c50').single.id, 'new-c50');
      expect(vm.programsForChannel('c299').single.id, 'old-c299');
      when(() => _guide(liveTv)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        if (int.parse(ids.first.substring(1)) < 200) {
          throw TimeoutException('Early stations still unavailable');
        }
        return {'Items': [for (final id in ids) _program('retry-$id', id)]};
      });
      await vm.handleBoundaryElapsed();
      expect(vm.programsForChannel('c299').single.id, 'retry-c299');
    });

    test('recording recovery restores the far page after a gap in a window move', () async {
      stubNumberedChannels(150);
      final vm = await loadFilter(GuideFilter.all, start: DateTime.utc(2026, 9, 11, 10));
      await vm.loadMorePrograms();
      await vm.loadMorePrograms();
      final target = vm.windowEnd;
      when(() => _guide(liveTv)).thenAnswer((inv) async {
        final ids = _requestedIds(inv);
        return {'Items': [], if (ids.contains('c50')) 'FailedChannelIds': ids};
      });
      expect(await vm.setWindowStart(target), isTrue);
      expect(vm.loadStateFor('c50'), GuideChannelLoadState.failed);
      expect(vm.loadStateFor('c149'), GuideChannelLoadState.loaded);
      var failRefresh = true;
      final recoveryRanges = <(DateTime, DateTime)>[];
      when(() => _guide(liveTv)).thenAnswer((inv) async {
        if (failRefresh) {
          failRefresh = false;
          throw const FormatException('Invalid recording refresh');
        }
        recoveryRanges.add((inv.namedArguments[#startDate] as DateTime, inv.namedArguments[#endDate] as DateTime));
        return {'Items': [
          for (final id in _requestedIds(inv)) _program('recovered-$id', id, start: target),
        ]};
      });
      final expectedEnd = vm.windowEnd;
      await vm.recordingChanged();
      expect(recoveryRanges, List.filled(3, (target, expectedEnd)));
      expect(vm.windowEnd, expectedEnd);
      expect(vm.programsForChannel('c149').map((p) => p.id), ['recovered-c149']);
      expect(vm.loadStateFor('c50'), GuideChannelLoadState.loaded);
    });

    test('recording recovery restores rows a time move took from pending scrolling', () async {
      stubNumberedChannels(100);
      final vm = await loadFilter(GuideFilter.all, start: DateTime.utc(2026, 9, 11, 10));
      final target = vm.windowEnd;
      final scrolling = Completer<Map<String, dynamic>>();
      clearInteractions(liveTv);
      when(() => _guide(liveTv)).thenAnswer((_) => scrolling.future);
      final oldPage = vm.loadMorePrograms();
      await pumpEventQueue();
      expect(verify(() => _guide(liveTv, captureChannelIds: true)).captured,
          [[for (var i = 50; i < 100; i++) 'c$i']]);

      when(() => _guide(liveTv)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        return {
          'Items': [if (ids.contains('c99')) _program('moved', 'c99', start: target)],
          if (ids.contains('c0')) 'FailedChannelIds': ids,
        };
      });
      expect(await vm.setWindowStart(target), isTrue);
      expect(vm.loadStateFor('c0'), GuideChannelLoadState.failed);
      expect(vm.programsForChannel('c99').single.id, 'moved');

      var failRefresh = true;
      final recoveryRanges = <(DateTime, DateTime)>[];
      when(() => _guide(liveTv)).thenAnswer((call) async {
        if (failRefresh) {
          failRefresh = false;
          throw const FormatException('Invalid recording refresh');
        }
        recoveryRanges.add((
          call.namedArguments[#startDate] as DateTime,
          call.namedArguments[#endDate] as DateTime,
        ));
        return {'Items': [
          for (final id in _requestedIds(call)) _program('recovered-$id', id, start: target),
        ]};
      });
      final expectedEnd = vm.windowEnd;
      await vm.recordingChanged();
      final recovered = vm.programsForChannel('c99').map((program) => program.id).toList();
      scrolling.complete({'Items': []});
      await oldPage;

      expect(recovered, ['recovered-c99']);
      expect(recoveryRanges, [(target, expectedEnd), (target, expectedEnd)]);
      expect(vm.windowEnd, expectedEnd);
      expect(vm.programsForChannel('c99').map((program) => program.id), recovered);
      expect(vm.programsForChannel('c99').single.startDate.isAtSameMomentAs(target), isTrue);
      expect(vm.loadStateFor('c0'), GuideChannelLoadState.loaded);
    });

    for (final cancelFirst in [false, true]) {
      test('a canceled time move resumes the recording badge refresh (cancel first: $cancelFirst)', () async {
        stubNumberedChannels(1);
        final start = DateTime.utc(2026, 9, 11, 10);
        final show = _program('show', 'c0', start: start);
        when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': [show]});
        final vm = LiveTvGuideViewModel(client, now: () => start);
        addTearDown(vm.dispose);
        await vm.load(windowStart: start);
        final target = vm.windowEnd;
        final refresh = Completer<Map<String, dynamic>>();
        final next = Completer<Map<String, dynamic>>();
        final updated = {'Items': [{...show, 'TimerId': 'recording'}]};
        var refreshReads = 0;
        when(() => _guide(liveTv, start: start))
            .thenAnswer((_) async => ++refreshReads == 1 ? await refresh.future : updated);
        when(() => _guide(liveTv, start: target)).thenAnswer((_) => next.future);

        final recording = vm.recordingChanged();
        await pumpEventQueue();
        expect(refreshReads, 1);
        final move = vm.setWindowStart(target, paging: true);
        await pumpEventQueue();
        expect(vm.pendingWindowStart, target);
        if (cancelFirst) vm.cancelPendingPage();
        refresh.complete(updated);
        await pumpEventQueue();
        if (!cancelFirst) {
          expect(refreshReads, 1);
          vm.cancelPendingPage();
        }
        next.complete({'Items': []});
        expect(await move, isFalse);
        await recording;
        await pumpEventQueue();
        expect(vm.windowStart, start);
        expect(refreshReads, 2);
        expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
      });
    }

    test('a channel search keeps recording badges current when it reuses cached rows', () async {
      final start = DateTime.utc(2026, 9, 11, 10);
      _stubChannels(liveTv, [
        {..._channel('c0'), 'Name': 'First station'},
        {..._channel('c1'), 'Name': 'Target station'},
      ]);
      final show = _program('show', 'c1', start: start);
      when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': [show]});
      final vm = LiveTvGuideViewModel(client, now: () => start);
      addTearDown(vm.dispose);
      await vm.load(windowStart: start);
      expect(vm.programsForChannel('c1').single.hasTimer, isFalse);

      final earlier = Completer<Map<String, dynamic>>();
      final latest = {'Items': [{...show, 'TimerId': 'recording'}]};
      var requests = 0;
      when(() => _guide(liveTv)).thenAnswer((_) async =>
          ++requests == 1 ? await earlier.future : latest);
      final refresh = vm.recordingChanged();
      await pumpEventQueue();
      expect(requests, 1);
      vm.setChannelQuery('Target');
      await pumpEventQueue();
      expect(vm.filteredChannels.single.id, 'c1');
      expect(requests, 1, reason: 'search uses the already loaded listing');
      earlier.complete({'Items': [show]});
      await refresh;
      await pumpEventQueue();

      expect(vm.programsForChannel('c1').single.hasTimer, isTrue);
      expect(requests, 2);
    });

    test('a favorite reorder does not lose the reached Guide page during recording recovery', () async {
      _stubChannels(liveTv, [for (var i = 0; i < 160; i++) _channel('c$i', number: '$i')]);
      final start = DateTime.utc(2026, 9, 11, 10);
      Map<String, dynamic> listings(List<String> ids) => {'Items': [
        for (final id in ids) _program('kept-$id', id, start: start),
      ]};
      when(() => _guide(liveTv)).thenAnswer((call) async => listings(_requestedIds(call)));
      final vm = LiveTvGuideViewModel(client, now: () => start, initialSortBy: ChannelSortBy.favoritesFirst);
      addTearDown(vm.dispose);
      await vm.load(windowStart: start);
      await vm.loadMorePrograms();
      await vm.loadMorePrograms();
      expect(vm.programsHighWater, 150);
      expect(vm.hasProgramsFor('c129'), isTrue);

      final held = Completer<Map<String, dynamic>>();
      final requests = <List<String>>[];
      when(() => _guide(liveTv)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        requests.add(ids);
        if (requests.length == 1) return {'Items': 'malformed'};
        if (requests.length == 2) return held.future;
        return listings(ids);
      });
      final recording = vm.recordingChanged();
      await pumpEventQueue();
      expect(requests, hasLength(2));
      expect(vm.state, GuideState.loading);
      final key = channelFavoriteKey(vm.channelForId('c149')!.rawData)!;
      userDataSync.publish(key, {'IsFavorite': true});
      vm.syncChannelUserData();
      expect(vm.filteredChannels.first.id, 'c149');
      held.complete(listings(requests[1]));
      await recording;
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(vm.hasProgramsFor('c129'), isTrue, reason: 'the original third page should still have its listings');
    });

    test('a malformed recording refresh cannot cancel an already pending time move', () async {
      stubNumberedChannels(1);
      final start = DateTime.utc(2026, 9, 11, 10);
      final show = _program('original', 'c0', start: start);
      when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': [show]});
      final vm = LiveTvGuideViewModel(client, now: () => start);
      addTearDown(vm.dispose);
      await vm.load(windowStart: start);
      final target = vm.windowEnd;
      final pendingPage = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv, start: target)).thenAnswer((_) => pendingPage.future);
      var olderReads = 0;
      when(() => _guide(liveTv, start: start)).thenAnswer((_) async {
        if (++olderReads == 1) return {'Items': 'malformed'};
        return {'Items': [show]};
      });
      clearInteractions(liveTv);

      final move = vm.setWindowStart(target, paging: true);
      await pumpEventQueue();
      verify(() => _guide(liveTv, start: target)).called(1);
      final recording = vm.recordingChanged();
      await pumpEventQueue();
      final stillPending = vm.pendingWindowStart;
      final stillShowing = vm.windowStart;

      pendingPage.complete({'Items': [
        {..._program('new-window', 'c0', start: target), 'TimerId': 'recording'},
      ]});
      final moved = await move;
      await recording;
      await pumpEventQueue();

      expect(olderReads, 1, reason: 'the malformed reply must not start a full reload of the old window');
      expect(stillShowing, start);
      expect(stillPending, target);
      expect(moved, isTrue);
      expect(vm.windowStart, target);
      expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
    });

    test('a failed time move lets recording recovery finish reloading the displayed rows', () async {
      stubNumberedChannels(120);
      final vm = await loadFilter(GuideFilter.all);
      await vm.loadMorePrograms();
      await vm.loadMorePrograms();
      expect(vm.programsHighWater, 120);
      final start = vm.windowStart;
      final target = vm.windowEnd;
      final firstOldPage = Completer<Map<String, dynamic>>();
      final firstNewPage = Completer<Map<String, dynamic>>();
      final oldBatches = <List<String>>[];
      var failRefresh = true;
      when(() => _guide(liveTv)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        if (failRefresh) {
          failRefresh = false;
          throw const FormatException('Invalid recording refresh');
        }
        if (call.namedArguments[#startDate] == target) {
          if (ids.contains('c0')) return firstNewPage.future;
          return {'Items': [], 'FailedChannelIds': ids};
        }
        oldBatches.add(ids);
        if (ids.contains('c0')) return firstOldPage.future;
        return {'Items': [for (final id in ids) _program('recovered-$id', id)]};
      });

      var recoveryFinished = false;
      final recovery = vm.recordingChanged().then((_) {
        recoveryFinished = true;
      });
      await pumpEventQueue();
      expect(oldBatches.single.last, 'c49');
      final move = vm.setWindowStart(target, paging: true);
      await pumpEventQueue();
      expect(vm.pendingWindowStart, target);
      firstOldPage.complete({'Items': []});
      await pumpEventQueue();
      final finishedBeforeMove = recoveryFinished;
      firstNewPage.complete({'Items': [], 'FailedChannelIds': oldBatches.first});
      expect(await move, isFalse);
      await recovery;

      expect(finishedBeforeMove, isTrue);
      expect(vm.windowStart, start);
      expect(oldBatches.map((batch) => batch.last), ['c49', 'c99', 'c119']);
      expect(vm.loadStateFor('c119'), GuideChannelLoadState.loaded);
      expect(vm.programsForChannel('c119').single.id, 'recovered-c119');
    });

    test('a recording recovery stops after two timeouts and retains the reached rows for Retry', () async {
      stubNumberedChannels(650);
      final vm = await loadFilter(GuideFilter.all);
      for (var page = 1; page < 12; page++) {
        await vm.loadMorePrograms();
      }
      expect(vm.programsHighWater, 600);
      var reads = 0;
      when(() => _guide(liveTv)).thenAnswer((_) async {
        if (++reads == 1) throw const FormatException('Invalid recording refresh');
        throw TimeoutException('Listings unavailable');
      });
      await vm.recordingChanged();
      expect(reads, 3);
      expect(vm.state, GuideState.ready);
      expect(vm.loadStateFor('c599'), GuideChannelLoadState.failed);
      expect(vm.loadStateFor('c600'), GuideChannelLoadState.loading);
      when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': []});
      await vm.retryFailedPrograms();
      expect(vm.loadStateFor('c599'), GuideChannelLoadState.loaded);
    });

    test('a failed recording reload is retried on re-entry until listings recover', () async {
      _stubChannels(liveTv, [_channel('c0')]);
      final vm = LiveTvGuideViewModel(client, now: () => DateTime(2026, 9, 11, 10, 10));
      await vm.load();
      var reads = 0;
      when(() => _guide(liveTv)).thenAnswer((_) async {
        if (++reads == 1) throw const FormatException('Invalid recording refresh');
        throw TimeoutException('Listings unavailable');
      });
      await vm.recordingChanged();
      expect(reads, 2);

      await vm.reloadIfStale();
      expect(reads, 3);
      when(() => _guide(liveTv)).thenAnswer((_) async => {
        'Items': [recorded(_program('p0', 'c0'))],
      });
      await vm.reloadIfRecordingsChanged();
      expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
      clearInteractions(liveTv);
      await vm.reloadIfStale();
      verifyNever(() => _guide(liveTv));
      vm.dispose();
    });

    test('a second recording change supersedes an in-flight reload', () async {
      _stubChannels(liveTv, [_channel('c0')]);
      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      final started = Completer<void>(), release = Completer<void>();
      var reads = 0;
      final program = _program('p0', 'c0');
      when(() => _guide(liveTv)).thenAnswer((_) async {
        if (++reads == 1) throw const FormatException('Invalid recording refresh');
        if (reads == 2) {
          started.complete();
          await release.future;
          return {'Items': [program]};
        }
        return {'Items': [recorded(program)]};
      });
      final first = vm.recordingChanged();
      await pumpEventQueue();
      expect(started.isCompleted, isTrue);
      await vm.recordingChanged();
      expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
      release.complete();
      await first;
      expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
      vm.dispose();
    });

  });

  final guideStart = DateTime.utc(2026, 9, 11, 10);
  GuideProgram listing(String id, {String channel = 'c0', String? name, String? episode,
      Map<String, dynamic> raw = const {}}) => GuideProgram(
    id: id, name: name ?? id, channelId: channel, episodeTitle: episode, rawData: raw,
    startDate: guideStart, endDate: guideStart.add(const Duration(minutes: 30)),
  );

  Future<Map<String, dynamic>> lookup() => liveTv.getProgram(any(), userId: any(named: 'userId'));

  test('browsing new listings evicts the oldest cached artwork first', () async {
    when(lookup).thenAnswer((inv) async => _program(inv.positionalArguments.first as String, 'c0'));
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    final cap = LiveTvGuideViewModel.artworkCacheCap;
    for (var i = 0; i <= cap; i++) {
      await vm.artworkSourceFor(listing('p$i'));
    }
    expect(vm.hasArtworkResult('p0'), isFalse);
    expect(vm.hasArtworkResult('p1'), isTrue);
    expect(vm.hasArtworkResult('p$cap'), isTrue);
  });

  testWidgets('retrying artwork refreshes the guide with the right art for both channels', (tester) async {
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    final first = listing('p1', name: 'Paid Programming');
    final second = listing('p2', channel: 'c1', name: 'Paid Programming');
    when(lookup).thenThrow(Exception('offline'));
    expect(await vm.artworkSourceFor(first), isNull);
    expect(vm.hasArtworkResult(first.id), isFalse);
    when(lookup).thenAnswer((inv) async {
      final id = inv.positionalArguments.first as String;
      return {..._program(id, id == first.id ? 'c0' : 'c1'), 'Name': first.name, 'ImageTags': {'Primary': 'tag-$id'}};
    });
    var redraws = 0;
    vm.addListener(() => redraws++);
    expect((await vm.artworkSourceFor(first))?.tag, 'tag-p1');
    expect(vm.hasArtworkResult(first.id), isTrue);
    expect((await vm.artworkSourceFor(second))?.tag, 'tag-p2');
    verify(lookup).called(3);
    expect(redraws, 0);
    await tester.pump(const Duration(milliseconds: 200));
    expect(redraws, 1);
  });

  for (final empty in [false, true]) {
    test('changing filters replaces queued artwork (empty lineup: $empty)', () async {
      final pending = <String, Completer<Map<String, dynamic>>>{};
      when(lookup).thenAnswer((inv) {
        final id = inv.positionalArguments.first as String;
        return (pending[id] = Completer<Map<String, dynamic>>()).future;
      });
      final vm = LiveTvGuideViewModel(client, now: () => guideStart);
      addTearDown(vm.dispose);
      vm.queueArtworkPrefetch([for (var i = 0; i < 5; i++) listing('p$i')]);
      expect(pending.keys, ['p0', 'p1', 'p2']);
      vm.queueArtworkPrefetch([if (!empty) listing('new')], replace: true);
      for (final id in ['p0', 'p1', 'p2']) {
        pending[id]!.complete(_program(id, 'c0'));
        await pumpEventQueue();
      }
      expect(pending.keys, ['p0', 'p1', 'p2', if (!empty) 'new']);
      pending['new']?.complete(_program('new', 'c0'));
      await pumpEventQueue();
    });
  }

  for (final offline in [false, true]) {
    test('redisplaying a 600-channel lineup bounds artwork requests (offline: $offline)', () {
      var reads = 0;
      when(lookup).thenAnswer((inv) async {
        reads++;
        if (offline) throw StateError('unavailable');
        final id = inv.positionalArguments.first as String;
        return _program(id, 'c${id.substring(1)}');
      });
      final programs = [for (var i = 0; i < 600; i++) listing('p$i', channel: 'c$i')];
      fakeAsync((clock) {
        final vm = LiveTvGuideViewModel(client, now: () => guideStart);
        try {
          vm.queueArtworkPrefetch(programs, replace: true);
          clock.flushMicrotasks();
          final settled = reads;
          expect(settled, offline ? lessThan(20) : programs.length);
          if (offline) expect(vm.artworkLookupsDisabled, isTrue);
          for (var i = 0; i < 3; i++) {
            vm.queueArtworkPrefetch(programs, replace: true);
            clock.flushMicrotasks();
          }
          expect(reads, settled);
          clock.elapse(const Duration(milliseconds: 200));
        } finally {
          vm.dispose();
        }
      });
    });
  }

  test('guide artwork uses its own poster, series poster, or parent thumbnail', () async {
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    final parent = {'ParentThumbItemId': 'parent', 'ParentThumbImageTag': 'thumb'};
    final series = {'SeriesId': 'series', 'SeriesPrimaryImageTag': 'poster'};
    for (final (raw, id, tag, thumb) in [
      (parent, 'parent', 'thumb', true),
      (series, 'series', 'poster', false),
      ({...parent, ...series, 'ImageTags': {'Primary': 'own'}}, 'p1', 'own', false),
    ]) {
      final source = await vm.artworkSourceFor(listing('p1', raw: raw));
      expect((source?.itemId, source?.tag, source?.isThumb), (id, tag, thumb));
    }
    verifyNever(lookup);
  });

  test('episode labels use the title and numbering available in the listing', () {
    String label(String? title, {int? season, int? episode}) =>
        listing('p1', episode: title, raw: {'ParentIndexNumber': ?season, 'IndexNumber': ?episode}).episodeLine;
    expect(label('The Reckoning', season: 1, episode: 5), 'The Reckoning (S1:E5)');
    expect(label('The Reckoning'), 'The Reckoning');
    expect(label(null, season: 2, episode: 9), '(S2:E9)');
    expect(label(null), isEmpty);
    expect(label('   '), isEmpty);
  });
}
