import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/models/live_tv_recording_state.dart';
import 'package:moonfin/data/services/user_data_sync.dart';
import 'package:moonfin/data/viewmodels/live_tv_guide_view_model.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/ui/widgets/live_tv/channel_carousel_overlay.dart';
import 'package:server_core/server_core.dart';

class _MockClient extends Mock implements MediaServerClient {}

class _MockLiveTvApi extends Mock implements LiveTvApi {}

class _GroupedLiveTvApi extends _MockLiveTvApi implements ChannelGroupApi {}

_GroupedLiveTvApi _useGroupedApi(MediaServerClient client) {
  final api = _GroupedLiveTvApi();
  when(() => client.liveTvApi).thenReturn(api);
  return api;
}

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
}) {
  bool? flag(GuideFilter f, String name) =>
      category == null ? any(named: name) : (category == f ? true : null);
  return api.getGuide(
    startDate: any(named: 'startDate'),
    endDate: any(named: 'endDate'),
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

void _stubChannels(LiveTvApi liveTv, List<Map<String, dynamic>> channels) {
  when(
    () => liveTv.getChannels(
      sortBy: any(named: 'sortBy'),
      sortOrder: any(named: 'sortOrder'),
      fields: any(named: 'fields'),
      enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
      userId: any(named: 'userId'),
      addCurrentProgram: any(named: 'addCurrentProgram'),
    ),
  ).thenAnswer((_) async => {'Items': channels});
}

List<Map<String, dynamic>> _numberedChannels(
  int count, {
  Set<int> favorites = const {},
  bool allFavorites = false,
}) =>
    List.generate(count, (i) {
      final row = _channel('c$i', number: '$i');
      if (allFavorites || favorites.contains(i)) row['UserData'] = {'IsFavorite': true};
      return row;
    });

Map<String, dynamic> _listings(
  Iterable<String> ids, {
  bool sports = false,
  DateTime? start,
}) => {
  'Items': [
    for (final id in ids) _program('p-$id', id, start: start, isSports: sports),
  ],
};

void main() {
  late _MockClient client;
  late _MockLiveTvApi liveTv;

  setUp(() {
    userDataSync.reset();
    client = _MockClient();
    liveTv = _MockLiveTvApi();
    when(() => client.liveTvApi).thenReturn(liveTv);
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    when(() => client.userId).thenReturn('user');
    when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': <dynamic>[]});
  });

  const all = (GuideFilter.all, null);
  const local = (GuideFilter.all, 'Local');
  final firstWindow = DateTime.utc(2026, 9, 11, 10);
  final nextWindow = firstWindow.add(const Duration(hours: 1));
  final firstDay = DateTime(2026, 9, 11, 10);
  final nextDay = firstDay.add(const Duration(days: 1));
  const sportsFilter = (GuideFilter.sports, null);
  const favoritesFilter = (GuideFilter.favorites, null);
  const emptyPage = <String, dynamic>{'Items': <dynamic>[]};

  LiveTvGuideViewModel makeGuide({
    GuideFilterChoice filter = all,
    ChannelSortBy? sortBy,
    DateTime Function()? now,
    String? query,
  }) {
    final vm = LiveTvGuideViewModel(
      client,
      includeChannelGroups: client.liveTvApi is ChannelGroupApi,
      initialFilter: filter,
      initialSortBy: sortBy,
      now: now,
    );
    if (query != null) vm.setChannelQuery(query);
    addTearDown(vm.dispose);
    return vm;
  }

  ChannelCarouselPrewarm warmAt(DateTime Function() now) =>
      ChannelCarouselPrewarm(client, now: now,
          viewModelFactory: (client) => LiveTvGuideViewModel(client, now: now));

  Future<void> withWarm(ChannelCarouselPrewarm warm,
      Future<void> Function(ChannelCarouselPrewarm) run) async {
    try {
      await run(warm);
    } finally {
      warm.dispose();
    }
  }

  _GroupedLiveTvApi stubGroups(
    List<Map<String, dynamic>> channels, {
    Map<String, Set<String>>? groups,
  }) {
    final api = _useGroupedApi(client);
    final lineup = ChannelGroupLineup(groups ?? {
      for (final row in channels) row['Id'] as String: {'Local'},
    }, channels: channels);
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async => lineup);
    return api;
  }

  List<List<String>> stubListings(
    FutureOr<Map<String, dynamic>> Function(List<String> ids, DateTime start) reply, {
    GuideFilter? category,
    List<DateTime>? windows,
  }) {
    final api = client.liveTvApi;
    final pages = <List<String>>[];
    when(() => _guide(api, category: category)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      final start = call.namedArguments[#startDate] as DateTime;
      pages.add(ids);
      windows?.add(start);
      return reply(ids, start);
    });
    return pages;
  }

  // Ordinary listings echo the requested stations. Record each page, including
  // failed attempts, before the test delays or rejects the response.
  List<List<String>> stubPages(
    FutureOr<void> Function(List<String> ids, int page) onRequest, {
    GuideFilter? category,
  }) {
    var page = 0;
    return stubListings((ids, _) async {
      await onRequest(ids, ++page);
      return _listings(ids);
    }, category: category);
  }

  List<List<String>> holdFirstPage(Completer<void> first) =>
      stubPages((_, n) => n == 1 ? first.future : null);

  List<List<String>> failSecondPage({Future<void>? firstPage}) => stubPages((_, page) async {
    if (page == 1 && firstPage != null) await firstPage;
    if (page == 2) throw TimeoutException('second listings page');
  });

  Future<void> selectFilter(LiveTvGuideViewModel vm, GuideFilter filter) {
    vm.setFilter(filter);
    return pumpEventQueue();
  }

  Completer<Map<String, dynamic>> holdListings(GuideFilter category, {DateTime? window}) {
    final page = Completer<Map<String, dynamic>>();
    stubListings((ids, start) {
      if (window == null || window == start) return page.future;
      return _listings(ids, sports: category == GuideFilter.sports);
    }, category: category);
    return page;
  }

  // Let the opening request reach its stub while the test still controls the reply.
  Future<(LiveTvGuideViewModel, Future<void>)> startGuide(
    GuideFilterChoice filter, {
    String? query,
    DateTime? windowStart,
    List<String>? initialChannelIds,
  }) async {
    final vm = makeGuide(filter: filter, query: query);
    final opening = vm.load(windowStart: windowStart, initialChannelIds: initialChannelIds);
    await pumpEventQueue();
    return (vm, opening);
  }

  Future<LiveTvGuideViewModel> loadGuide({
    GuideFilterChoice filter = all,
    ChannelSortBy? sortBy,
    DateTime? windowStart,
    String? query,
    DateTime Function()? now,
  }) async {
    final vm = makeGuide(filter: filter, sortBy: sortBy, query: query, now: now);
    await vm.load(windowStart: windowStart);
    return vm;
  }

  Future<void> searchFor(LiveTvGuideViewModel vm, String query) {
    vm.setChannelQuery(query);
    return pumpEventQueue();
  }

  void stubUnfavorite(String id) {
    final library = _MockUserLibraryApi();
    when(() => client.userLibraryApi).thenReturn(library);
    when(() => library.unmarkFavorite(id)).thenAnswer((_) async {});
  }

  void syncFavorite(LiveTvGuideViewModel vm, String id, bool favorite) {
    userDataSync.publish(id, {'IsFavorite': favorite});
    vm.syncChannelUserData();
  }

  void expectGuide(LiveTvGuideViewModel vm, GuideFilterChoice filter, {
    GuideState state = GuideState.ready,
    List<String>? ids,
  }) {
    expect(vm.state, state);
    expect(vm.filterChoice, filter);
    if (ids != null) expect(vm.filteredChannels.map((c) => c.id), ids);
  }

  void expectStation(LiveTvGuideViewModel vm, String id, {String? programId}) {
    expect(vm.filteredChannels.single.id, id);
    expect(vm.programsForChannel(id).single.id, programId ?? 'p-$id');
  }

  test('channel Search folds accents within a group', () async {
    const names = ['Caf\u00e9 One', 'Cafe\u0301 Two', 'Cafe Three', 'Caf\u00e9 Four'];
    stubGroups([
      for (final (i, name) in names.indexed) _channel('c$i', number: '$i')..['Name'] = name,
    ], groups: {
      for (var i = 0; i < names.length; i++) 'c$i': {i == 3 ? 'Other' : 'Local'},
    });
    stubListings((_, _) => emptyPage);
    final vm = await loadGuide(filter: local);
    for (final query in [' CAF\u00c9 ', 'CAFE\u0301', 'cafe']) {
      vm.setChannelQuery(query);
      expect(vm.filteredChannels.map((channel) => channel.name), names.take(3));
      expect(vm.surfingChannels.map((channel) => channel.id), ['c0', 'c1', 'c2']);
    }
  });

  test('filtered lineup is reused until its channels or selection change', () async {
    final channels = _numberedChannels(65);
    final api = stubGroups(channels, groups: {
      for (var i = 0; i < channels.length; i++) 'c$i': {i < 60 ? 'Local' : 'Other'},
    });
    stubListings((_, _) => emptyPage);
    final vm = await loadGuide(filter: local, sortBy: ChannelSortBy.number);

    final localRows = vm.filteredChannels;
    expect(localRows, hasLength(60));
    await vm.loadMorePrograms();
    expect(vm.filteredChannels, same(localRows));
    await searchFor(vm, 'Ch c5');
    final searchRows = vm.filteredChannels;
    expect(searchRows.map((c) => c.id), ['c5', for (var i = 50; i < 60; i++) 'c$i']);
    expect(vm.filteredChannels, same(searchRows));
    expect(vm.surfingChannels, same(localRows));
    await searchFor(vm, 'Ch c6');
    expect(vm.filteredChannels.map((c) => c.id), ['c6']);
    await searchFor(vm, '');
    expect(vm.filteredChannels, same(localRows));

    vm.setSortBy(ChannelSortBy.favoritesFirst);
    await pumpEventQueue();
    final sortedRows = vm.filteredChannels;
    expect(sortedRows, isNot(same(localRows)));
    syncFavorite(vm, 'c59', true);
    await pumpEventQueue();
    expect(vm.filteredChannels.first.id, 'c59');
    expect(vm.filteredChannels.first.isFavorite, isTrue);
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(vm.filteredChannels.map((c) => c.id), ['c59']);

    vm.setFilter(GuideFilter.all, group: 'Other');
    await pumpEventQueue();
    expect(vm.filteredChannels.map((c) => c.id), [for (var i = 60; i < 65; i++) 'c$i']);
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async =>
        ChannelGroupLineup(const {'c0': {'Other'}}, channels: channels));
    await vm.load();
    expect(vm.filteredChannels.map((c) => c.id), ['c0']);
  });

  test('category Search rechecks a listing when a recording changes during lookup', () async {
    _stubChannels(liveTv, _numberedChannels(201));
    final beforeRecording = Completer<Map<String, dynamic>>();
    var lookups = 0;
    stubListings((ids, _) {
      if (!ids.contains('c200')) return _listings(ids, sports: true);
      if (++lookups == 1) return beforeRecording.future;
      final recorded = _program('p-c200', 'c200', isSports: true)..['TimerId'] = 'recording';
      return {'Items': [recorded]};
    }, category: GuideFilter.sports);
    final vm = await loadGuide(filter: sportsFilter);
    await searchFor(vm, 'c200');
    expect(lookups, 1);

    await vm.recordingChanged();
    beforeRecording.complete(_listings(['c200'], sports: true));
    await pumpEventQueue();

    expect(lookups, 2);
    expect(vm.programsForChannel('c200').single.hasTimer, isTrue);
  });

  test('a Search entered during category opening rechecks the new window', () async {
    _stubChannels(liveTv, _numberedChannels(201));
    final secondPage = Completer<Map<String, dynamic>>();
    final windows = <DateTime>[];
    final requests = stubListings((ids, start) {
      if (start != firstWindow) return emptyPage;
      if (ids.contains('c200')) return secondPage.future;
      return _listings(['c0'], sports: true, start: start);
    }, category: GuideFilter.sports, windows: windows);
    final (vm, opening) = await startGuide(sportsFilter, windowStart: firstWindow);
    expect(requests.last, ['c200']);

    await vm.setWindowStart(nextWindow);
    vm.setChannelQuery('Ch c0');
    secondPage.complete(emptyPage);
    await opening;

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels, isEmpty);
    expect(windows, contains(nextWindow));
  });

  for (final (superseded, cached) in [(false, false), (true, false), (true, true)]) {
    test('an incomplete preview refresh can retry (superseded: $superseded, cached: $cached)', () async {
      _stubChannels(liveTv, _numberedChannels(2));
      final preview = Completer<void>();
      final interruptedCall = cached ? 2 : 1;
      var previewCalls = 0;
      stubListings((ids, start) async {
        if (ids.contains('c1') && ++previewCalls == interruptedCall) {
          if (!superseded) throw TimeoutException('preview listings');
          await preview.future;
        }
        return _listings(ids, start: start);
      });
      stubListings((ids, start) => _listings(['c0'], sports: true, start: start),
          category: GuideFilter.sports);
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: sportsFilter,
        now: () => firstWindow,
        previewChannelId: 'c1',
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: firstWindow);
      if (cached) await vm.recordingChanged();
      final states = <GuideState>[];
      vm.addListener(() => states.add(vm.state));

      final refresh = vm.recordingChanged();
      if (superseded) {
        await pumpEventQueue();
        expect(previewCalls, interruptedCall);
        await vm.replacePrograms(channelIds: ['c0'], from: firstWindow, to: nextWindow);
        preview.complete();
      }
      await refresh;
      expect(vm.filteredChannels.single.id, 'c0');
      expect(states, isNot(contains(GuideState.loading)));
      expect(vm.unfilteredProgramsForChannel('c1'), hasLength(cached ? 1 : 0));

      await vm.reloadIfRecordingsChanged();
      expect(previewCalls, interruptedCall + 1);
      expect(vm.unfilteredProgramsForChannel('c1').single.id, 'p-c1');
    });
  }

  test('a retired recording refresh skips the uncached mini-player preview', () async {
    const previewId = 'c50';
    _stubChannels(liveTv, _numberedChannels(51));
    final held = Completer<void>();
    var holdRefresh = false;
    final requests = stubListings((ids, start) async {
      if (holdRefresh && start == firstWindow) await held.future;
      return _listings(ids, start: start);
    });
    stubListings(
      (ids, start) => _listings(ids.where((id) => id == 'c0'), sports: true, start: start),
      category: GuideFilter.sports,
    );
    final vm = LiveTvGuideViewModel(
      client,
      initialSortBy: ChannelSortBy.number,
      now: () => firstWindow,
      previewChannelId: previewId,
    );
    addTearDown(vm.dispose);
    await vm.load(windowStart: firstWindow);
    await selectFilter(vm, GuideFilter.sports);
    final firstPage = requests.single;
    expect(firstPage, hasLength(50));
    expect(firstPage, isNot(contains(previewId)));
    requests.clear();

    holdRefresh = true;
    final refresh = vm.recordingChanged();
    await pumpEventQueue();
    expect(requests, [firstPage]);
    await vm.setWindowStart(nextWindow);
    held.complete();
    await refresh;

    expect(requests, [firstPage, firstPage]);
    expect(vm.unfilteredProgramsForChannel(previewId), isEmpty);
    expect(vm.unfilteredProgramsForChannel('c0').single.startDate, nextWindow.toLocal());
  });

  test('group search keeps the surfing lineup and partial replies retain confirmed groups', () async {
    final api = _useGroupedApi(client);
    final channels = [for (final id in ['1', '2', '3']) _channel(id, number: '10$id')];
    final lineup = ChannelGroupLineup(const {
      '1': {'Local'},
      '2': {'Other'},
      '3': {'Local'},
    }, channels: channels);
    final partial = ChannelGroupLineup(
      const {'1': {'Local'}, 'private': {'Hidden'}},
      channels: [channels.first, _channel('private')],
      partial: true,
      unresolvedChannelIds: const {'2', '3'},
    );
    final replies = <ChannelGroupLineup?>[lineup, partial, null, lineup];
    _stubChannels(api, channels);
    stubListings((_, _) => emptyPage);
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async =>
        replies.removeAt(0) ?? (throw TimeoutException('Moonbase')));

    final vm = await loadGuide();
    expect(vm.availableGroups, ['Local', 'Other']);
    expect(vm.channelCountForGroup('Local'), 2);
    vm.setFilter(GuideFilter.all, group: 'Local');
    for (final (query, expected) in [('103', ['3']), ('102', <String>[])]) {
      vm.setChannelQuery(query);
      expect(vm.filteredChannels.map((c) => c.id), expected);
      expect(vm.surfingChannels.map((c) => c.id), ['1', '3']);
    }
    vm.setChannelQuery('');
    await vm.load();
    expectGuide(vm, local, ids: ['1']);
    expect(vm.availableGroups, ['Local']);
    expect(vm.channelCountForGroup('Local'), 1);

    vm.setFilter(GuideFilter.all);
    expect(vm.filteredChannels.map((c) => c.id), ['1', '2', '3']);
    expect(vm.groupsForChannel('2'), isEmpty);
    vm.setFilter(GuideFilter.all, group: 'Local');
    await vm.load();
    expectGuide(vm, all, ids: ['1', '2', '3']);
    expect(vm.availableGroups, isEmpty);
    await vm.load();
    expect(vm.availableGroups, ['Local', 'Other']);
    expectGuide(vm, local, ids: ['1', '3']);
  });

  for (final outcome in ['restored', 'cancelled', 'removed', 'new viewer']) {
    test('group recovery after a partial reply: $outcome', () async {
      final api = _useGroupedApi(client);
      final channels = [_channel('one'), _channel('two')];
      final complete = ChannelGroupLineup(const {
        'one': {'Local'},
        'two': {'Other'},
      }, channels: channels);
      var reply = complete;
      when(() => api.getChannelGroups(userId: any(named: 'userId')))
          .thenAnswer((_) async => reply);
      _stubChannels(api, channels);
      stubPages((_, _) {});

      final vm = await loadGuide(filter: local);
      expectGuide(vm, local, ids: ['one']);
      reply = ChannelGroupLineup(
        const {'two': {'Other'}},
        partial: true,
        unresolvedChannelIds: const {'one'},
      );
      await vm.load();
      expectGuide(vm, all, ids: ['one', 'two']);
      expect(vm.availableGroups, ['Other']);

      switch (outcome) {
        case 'cancelled':
          vm.setFilter(GuideFilter.all);
        case 'removed':
          reply = ChannelGroupLineup(const {}, channels: channels);
          await vm.load();
        case 'new viewer':
          userDataSync.reset();
          when(() => client.userId).thenReturn('next');
      }
      reply = complete;
      await vm.load();
      final restored = outcome == 'restored';
      expectGuide(vm, restored ? local : all, ids: ['one', if (!restored) 'two']);
    });
  }

  for (final filter in [GuideFilter.sports, GuideFilter.favorites]) {
    test('opening $filter requests only the selected filter', () async {
      _stubChannels(liveTv, _numberedChannels(60, favorites: {59}));
      final sports = filter == GuideFilter.sports;
      final requests = stubListings((ids, _) =>
          _listings(ids.where((id) => id == 'c59'), sports: sports), category: filter);
      final vm = await loadGuide(filter: (filter, null));

      expectGuide(vm, (filter, null));
      expectStation(vm, 'c59');
      expect(requests.single, sports ? List.generate(60, (i) => 'c$i') : ['c59']);
      verify(() => _guide(liveTv)).called(1);
    });
  }

  for (final (reloading, favoriting) in [(false, false), (true, false), (true, true)]) {
    test('Favorites follows Search and favorites while loading (reload: $reloading, favorite: $favoriting)', () async {
      final channels = _numberedChannels(61);
      for (final (index, channel) in channels.indexed) {
        channel['Name'] = index == 60 && !favoriting ? 'West' : 'East $index';
        channel['UserData'] = {'IsFavorite': index != 60 || !favoriting};
      }
      _stubChannels(liveTv, channels);
      final pending = Completer<void>();
      var held = false;
      stubListings((ids, window) async {
        if (window == nextWindow && ids.contains('c59')) {
          held = true;
          await pending.future;
        }
        return _listings(ids, start: window);
      });
      final vm = makeGuide(filter: favoritesFilter);
      if (reloading) await vm.load(windowStart: firstWindow);
      await searchFor(vm, 'East');

      final loading = reloading
          ? vm.shiftWindow(const Duration(hours: 1))
          : vm.load(windowStart: nextWindow);
      await pumpEventQueue();
      expect(held, isTrue);
      expect(vm.state, reloading ? GuideState.loading : GuideState.ready);
      if (favoriting) {
        syncFavorite(vm, 'c60', true);
      } else {
        vm.setChannelQuery('');
      }
      pending.complete();
      await loading;

      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c60').map((listing) => listing.startDate.toUtc()), [nextWindow]);
    });
  }

  test('returning to All Channels during opening replaces its failed page', () async {
    _stubChannels(liveTv, _numberedChannels(60, favorites: {59}));
    final first = Completer<void>();
    final favorites = Completer<void>();
    final pages = stubPages((ids, page) async {
      if (page == 1) await first.future;
      if (ids.singleOrNull == 'c59') await favorites.future;
    });

    final (vm, opening) = await startGuide(all);
    final firstPage = pages.single;
    expect(firstPage, hasLength(50));
    vm.setFilter(GuideFilter.favorites);
    first.completeError(TimeoutException('obsolete All Channels page'));
    await pumpEventQueue();
    expect(pages.last, ['c59']);

    vm.setFilter(GuideFilter.all);
    favorites.complete();
    await opening;

    expectGuide(vm, all);
    expect(pages, [firstPage, ['c59'], firstPage]);
    expect(vm.programsForChannel('c0').single.id, 'p-c0');
  });

  for (final empty in [false, true]) {
    test(empty
        ? 'reopening Sports restarts its canceled opening page'
        : 'opening Sports can switch to All Channels while listings load', () async {
      _stubChannels(liveTv, [_channel('c0')]);
      final first = Completer<Map<String, dynamic>>();
      var requests = 0;
      stubListings((ids, _) => _listings(ids), category: GuideFilter.all);
      stubListings((ids, _) => ++requests == 1 ? first.future : _listings(ids, sports: true),
          category: GuideFilter.sports);
      final (vm, opening) = await startGuide(sportsFilter);
      expect(requests, 1);
      verifyNever(() => _guide(liveTv, category: GuideFilter.all));
      vm.setFilter(GuideFilter.all);
      first.complete({'Items': [if (!empty) _program('sports', 'c0', isSports: true)]});
      await opening;
      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c0').single.id, 'p-c0');
      verify(() => _guide(liveTv, category: GuideFilter.all)).called(1);

      await selectFilter(vm, GuideFilter.sports);
      expectGuide(vm, sportsFilter, ids: ['c0']);
      expect(requests, 2);
    });
  }

  for (final (filter, reload) in [
    (GuideFilter.sports, false),
    (GuideFilter.favorites, false),
    (GuideFilter.sports, true),
  ]) {
    test(reload
        ? 'the new category owns loading during a date reload'
        : 'changing the filter from $filter during opening keeps Kids loading', () async {
      _stubChannels(liveTv, [_channel('c0')..['UserData'] = {'IsFavorite': true}]);
      final first = reload
          ? holdListings(GuideFilter.sports, window: nextDay)
          : holdListings(filter == GuideFilter.favorites ? GuideFilter.all : filter);
      final kids = holdListings(GuideFilter.kids);
      final vm = makeGuide(filter: (filter, null));
      if (reload) await vm.load(windowStart: firstDay);
      final loading = reload ? vm.setDate(nextDay) : vm.load();
      await pumpEventQueue();
      await selectFilter(vm, GuideFilter.kids);
      first.complete({'Items': [_program('sports', 'c0', isSports: true)]});
      // Reload waits for Kids, whereas opening can finish with Kids still pending.
      if (!reload) await loading;
      await pumpEventQueue();
      expect(vm.state, GuideState.loading);
      kids.complete({'Items': [_program('kids', 'c0', start: reload ? nextDay : null, isKids: true)]});
      await loading;
      await pumpEventQueue();
      expectGuide(vm, (GuideFilter.kids, null));
      expect(vm.programsForChannel('c0').single.id, 'kids');
    });
  }

  for (final viaAllChannels in [false, true]) {
    test('Favorites loads its own listings during opening (via All Channels: $viaAllChannels)', () async {
      _stubChannels(liveTv, _numberedChannels(60, favorites: {59}));
      final sports = holdListings(GuideFilter.sports);
      final allChannels = Completer<void>();
      final requests = stubPages((ids, _) => ids.length > 1 ? allChannels.future : null,
          category: GuideFilter.all);
      final (vm, opening) = await startGuide(sportsFilter);
      if (viaAllChannels) {
        vm.setFilter(GuideFilter.all);
        sports.complete(emptyPage);
        await pumpEventQueue();
        expect(requests.single, hasLength(50));
      }
      vm.setFilter(GuideFilter.favorites);
      if (viaAllChannels) {
        allChannels.complete();
      } else {
        sports.complete(emptyPage);
      }
      await opening;

      expectGuide(vm, favoritesFilter);
      expect(requests, hasLength(viaAllChannels ? 2 : 1));
      expect(requests.last, ['c59']);
      expect(vm.programsForChannel('c59').single.id, 'p-c59');
    });
  }

  test('clearing Search during the first category lookup resumes the failed page', () async {
    _stubChannels(liveTv, _numberedChannels(201));
    final browse = Completer<Map<String, dynamic>>();
    final search = Completer<Map<String, dynamic>>();
    var pageRequests = 0;
    stubListings((ids, _) {
      if (ids.singleOrNull == 'c200') return search.future;
      if (++pageRequests == 1) return browse.future;
      return {'Items': [_program('sports', 'c0', isSports: true)]};
    }, category: GuideFilter.sports);
    final (vm, opening) = await startGuide(sportsFilter);
    vm.setChannelQuery('Ch c200');
    browse.completeError(TimeoutException('browse'));
    await pumpEventQueue();
    vm.setChannelQuery('');
    search.complete(emptyPage);
    await opening;

    expectGuide(vm, sportsFilter, ids: ['c0']);
    expect(pageRequests, 2);
  });

  for (final (name, openingFilter, target, firstIds, id) in [
    ('a late Favorites opening failure does not block All Channels', favoritesFilter, all, ['c59'], 'c0'),
    ('a late All Channels opening failure does not block Favorites', all, favoritesFilter, ['c0', 'c1'], 'c1'),
    ('an obsolete first-page failure does not hide the active search', all, null, List.generate(50, (i) => 'c$i'), 'c59'),
  ]) {
    test(name, () async {
      final last = target == favoritesFilter ? 1 : 59;
      _stubChannels(liveTv, _numberedChannels(last + 1, favorites: target == null ? {} : {last}));
      final first = Completer<void>();
      final requests = holdFirstPage(first);
      final (vm, opening) = await startGuide(openingFilter);
      expect(requests.single, firstIds);
      if (target == null) {
        vm.setChannelQuery('Ch $id');
      } else {
        vm.setFilter(target.$1);
      }
      first.completeError(TimeoutException('obsolete listings'));
      await opening;
      expect(vm.state, GuideState.ready);
      expect(requests, hasLength(2));
      if (target != all) expect(requests.last, [id]);
      if (target == null) expect(vm.filteredChannels.single.id, id);
      expect(vm.programsForChannel(id).single.id, 'p-$id');
    });
  }

  for (final filter in [GuideFilter.all, GuideFilter.favorites]) {
    test('clearing $filter search can be retried after a listings failure', () async {
      _stubChannels(liveTv, _numberedChannels(120, favorites: {118, 119}));
      final requests = failSecondPage();
      final vm = await loadGuide(filter: (filter, null), query: 'Ch c119');

      final favorites = filter == GuideFilter.favorites;
      final missing = favorites ? 'c118' : 'c0';
      expect(requests, [['c119']]);
      expect(vm.hasProgramsFor(missing), isFalse);
      await searchFor(vm, '');
      expect(requests, hasLength(2));
      expect(requests.last, favorites ? ['c118'] : contains('c0'));
      expect(vm.state, GuideState.error);

      await vm.retry();
      expect(requests, hasLength(3));
      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel(missing).single.id, 'p-$missing');
      if (favorites) expect(requests.last, ['c118', 'c119']);
    });
  }


  test('clearing Search during a pending page keeps Retry for the replacement', () async {
    _stubChannels(liveTv, _numberedChannels(52)..first['Name'] = 'Outside Search');
    final pending = Completer<void>();
    final failure = TimeoutException('unfiltered listings after Search');
    var offline = true;
    stubPages((ids, _) async {
      if (ids.singleOrNull == 'c51') await pending.future;
      if (offline && ids.contains('c0')) throw failure;
    });
    final vm = await loadGuide(query: 'Ch c');
    final page = vm.loadMorePrograms();
    await pumpEventQueue();
    vm.setChannelQuery('');
    pending.complete();
    await page;
    await pumpEventQueue();

    expect(vm.error, same(failure));
    offline = false;
    await vm.retry();
    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c0').single.id, 'p-c0');
  });

  for (final narrowSearch in [false, true]) {
    test('opening Favorites only fetches the current Search (narrow: $narrowSearch)', () async {
      _stubChannels(liveTv, _numberedChannels(60, allFavorites: true));
      final firstPage = Completer<void>();
      final requests = failSecondPage(firstPage: firstPage.future);
      final (vm, opening) = await startGuide(favoritesFilter, query: 'Ch');
      expect(requests.single, hasLength(50));
      if (narrowSearch) vm.setChannelQuery('Ch c0');
      firstPage.complete();
      await opening;

      expect(requests, hasLength(narrowSearch ? 1 : 2));
      expect(vm.state, narrowSearch ? GuideState.ready : GuideState.error);
      if (narrowSearch) {
        expect(vm.filteredChannels.single.id, 'c0');
        expect(vm.hasProgramsFor('c0'), isTrue);
      } else {
        final failed = requests.last;
        await vm.retry();
        expect(requests.skip(2), [failed]);
        expect(vm.state, GuideState.ready);
        expect(vm.hasProgramsFor('c59'), isTrue);
      }
    });
  }

  for (final change in ['window move', 'sort', 'refresh', 'refresh then leave']) {
    test('Favorites Search restoration follows a $change', () async {
      _stubChannels(liveTv, _numberedChannels(120, favorites: {118, 119}));
      final next = firstWindow.add(const Duration(minutes: 30));
      final stale = Completer<void>();
      var restores = 0;
      stubListings((ids, start) async {
        if (start == firstWindow && ids.contains('c118') && ++restores == 1) await stale.future;
        return _listings(ids, start: start);
      });
      void failRestore() => stale.completeError(TimeoutException('old Favorites listings'));
      final vm = await loadGuide(filter: favoritesFilter, sortBy: ChannelSortBy.name, query: 'Ch c119', windowStart: firstWindow);
      await searchFor(vm, '');
      expect(restores, 1);

      if (change == 'sort') {
        vm.setSortBy(ChannelSortBy.number);
      } else if (change == 'window move') {
        await vm.setWindowStart(next, livePosition: true);
      } else {
        await vm.replacePrograms(channelIds: ['c119'], from: firstWindow, to: next);
        if (change == 'refresh then leave') vm.setFilter(GuideFilter.all);
        failRestore();
      }
      await pumpEventQueue();
      if (change == 'refresh then leave') {
        expectGuide(vm, all);
        expect(vm.hasProgramsFor('c118'), isFalse);
        return;
      }
      final window = change == 'window move' ? next : firstWindow;
      expect(vm.programsForChannel('c118').single.startDate.toUtc(), window);
      expect(vm.programsForChannel('c119').single.startDate.toUtc(), window);
      if (!stale.isCompleted) {
        failRestore();
        await pumpEventQueue();
      }
      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c118').single.startDate.toUtc(), window);
    });
  }

  test('guide opening loads the named group selected during Favorites', () async {
    stubGroups(_numberedChannels(62, favorites: {59}), groups: {'c60': {'Local'}});
    final initial = Completer<void>();
    final favorites = Completer<void>();
    final requests = stubPages((ids, _) async {
      if (ids.contains('c0')) await initial.future;
      if (ids.contains('c59')) await favorites.future;
    });
    final (vm, loading) = await startGuide(all);
    vm.setFilter(GuideFilter.favorites);
    initial.complete();
    await pumpEventQueue();
    expect(requests.last, ['c59']);
    vm.setFilter(GuideFilter.all, group: 'Local');
    favorites.complete();
    await loading;

    expectGuide(vm, local);
    expect(requests.last, ['c60']);
    expect(vm.programsForChannel('c60').single.id, 'p-c60');
  });

  for (final offset in [-8, 8, 0]) {
    final targeted = offset == 0;
    test(targeted
        ? 'a playback-only station loads listings in the current carousel window'
        : 'carousel replaces a loaded Guide window outside now (offset: $offset)', () async {
      var now = firstWindow;
      _stubChannels(liveTv, [_channel('c0')]);
      final windows = <DateTime>[];
      final requests = stubListings((ids, start) => _listings(ids, start: start), windows: windows);
      final vm = makeGuide(now: () => now);
      final start = now.add(Duration(hours: offset));
      await vm.load(windowStart: start, initialChannelIds: targeted ? ['c0', 'cold'] : null);
      expect(windows.single.toUtc(), start);
      if (targeted) {
        expect(requests.single, ['c0', 'cold']);
        expect(vm.unfilteredProgramsForChannel('cold').single.id, 'p-cold');
        now = now.add(const Duration(hours: 8));
      }

      final visible = [if (!targeted) 'c0', 'new'];
      await vm.ensureProgramsForChannels(visible, fromPlaybackLineup: true);
      await vm.ensureProgramsForChannels(visible, fromPlaybackLineup: true);
      final liveStart = now.subtract(LiveTvGuideViewModel.rollingRefreshLookback);
      expect(windows.map((date) => date.toUtc()), [start, liveStart]);
      expect(requests.last, visible);
      for (final id in visible) {
        final program = vm.unfilteredProgramsForChannel(id).single;
        expect(program.id, 'p-$id');
        expect(program.startDate.toUtc(), liveStart);
      }
    });
  }

  test('a refresh retires a carousel batch until the next visible load', () async {
    var now = firstWindow;
    _stubChannels(liveTv, [_channel('c0')]);
    final pending = Completer<Map<String, dynamic>>();
    final requestedStarts = <DateTime>[];
    stubListings((ids, start) {
      if (ids.contains('outside')) {
        requestedStarts.add(start.toUtc());
        if (requestedStarts.length == 1) return pending.future;
      }
      return _listings(ids, start: start);
    });
    final vm = await loadGuide(now: () => now, windowStart: firstWindow);
    final visible = vm.ensureProgramsForChannels(['outside'], fromPlaybackLineup: true);
    await pumpEventQueue();
    now = vm.windowEnd.add(const Duration(minutes: 1));
    await vm.refreshCarouselPrograms();
    pending.complete(_listings(['outside']));
    await visible;

    expect(requestedStarts, [firstWindow]);
    expect(vm.hasUnfilteredListingsFor('outside'), isFalse);
    await vm.ensureProgramsForChannels(['outside'], fromPlaybackLineup: true);
    final liveStart = now.subtract(LiveTvGuideViewModel.rollingRefreshLookback);
    expect(requestedStarts, [firstWindow, liveStart]);
    expect(vm.unfilteredProgramsForChannel('outside').single.startDate.toUtc(), liveStart);
  });

  test('superseded carousel listings are not kept for later refreshes', () async {
    _stubChannels(liveTv, [_channel('c0')]);
    final pending = Completer<Map<String, dynamic>>();
    stubListings((ids, _) => ids.contains('left') ? pending.future : _listings(ids));
    final vm = await loadGuide();
    var current = true;
    final request = vm.ensureProgramsForChannels(
      ['left'],
      isCurrent: () => current,
      fromPlaybackLineup: true,
    );
    await pumpEventQueue();
    current = false;
    pending.complete(_listings(['left']));
    await request;

    expect(vm.hasUnfilteredListingsFor('left'), isFalse);
  });

  for (final change in ['tune', 'recordings', 'viewer', 'window']) {
    test('adopted carousel listings respect a later $change change', () async {
      var now = firstWindow;
      final vm = makeGuide(now: () => now);
      final pending = Completer<Map<String, dynamic>>();
      const ids = ['first', 'second', 'offscreen'];
      stubListings((_, _) => pending.future);
      vm.setCarouselTune(['old']);
      var visible = true;
      final request = vm.ensureProgramsForChannels(ids,
          fromPlaybackLineup: true, isCurrent: () => visible);
      await pumpEventQueue();
      vm.setCarouselTune(['first']);
      expect(vm.adoptPendingCarouselTune('first'), isNotNull);
      visible = false;
      switch (change) {
        case 'tune':
          vm.setCarouselTune(['second']);
          expect(vm.adoptPendingCarouselTune('second'), isNotNull);
        case 'recordings':
          notifyLiveTvRecordingsChanged();
        case 'viewer':
          when(() => client.userId).thenReturn('next');
        case 'window':
          now = now.add(const Duration(hours: 3));
      }
      pending.complete(_listings(ids, start: firstWindow));
      await request;
      expect(vm.hasProgramsFor('first'), isFalse);
      expect(vm.hasProgramsFor('second'), change == 'tune');
      expect(vm.hasProgramsFor('offscreen'), isFalse);
    });
  }

  test('a superseded targeted open cannot update the current lineup', () async {
    _stubChannels(liveTv, [_channel('c0')]);
    final retired = Completer<void>();
    final requests = holdFirstPage(retired);
    final (vm, first) = await startGuide(all, initialChannelIds: ['retired']);
    await vm.load(initialChannelIds: ['current']);
    retired.complete();
    await first;

    expect(requests, [['retired'], ['current']]);
    expect(vm.hasUnfilteredListingsFor('retired'), isFalse);
    expect(vm.hasUnfilteredListingsFor('current'), isTrue);
  });

  test('cold carousel discovery preserves listings already loaded for a new lineup', () async {
    final api = _useGroupedApi(client);
    liveTv = api;
    final discovery = Completer<ChannelGroupLineup>();
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) => discovery.future);
    final oldListings = Completer<void>();
    final requests = stubListings((ids, start) async {
      if (ids.contains('old')) await oldListings.future;
      return _listings(ids, start: start);
    });
    final (vm, opening) = await startGuide(all, initialChannelIds: ['old']);
    await vm.ensureProgramsForChannels(['new'], fromPlaybackLineup: true);

    discovery.complete(ChannelGroupLineup(const {}, channels: [_channel('old')]));
    await pumpEventQueue();
    final keptNewListings = vm.hasUnfilteredListingsFor('new');
    oldListings.complete();
    await opening;

    expect(requests, [['new'], ['old']]);
    expect(keptNewListings, isTrue);
    expect(vm.hasUnfilteredListingsFor('new'), isTrue);
  });

  for (final (name, choice, clearSearchFrom) in [
    ('shared listings recover in a named group', local, null),
    ('shared listings recover in Favorites Search', favoritesFilter, null),
    ('shared listings recover in All Channels Search', all, null),
    ('clearing Favorites Search recovers a failed shared request', favoritesFilter, favoritesFilter),
    ('Browse to Favorites recovers a failed All Channels Search', favoritesFilter, all),
  ]) {
    for (final retryFails in [false, true]) {
      test('$name (retry fails: $retryFails)', () async {
        final clearFavorites = clearSearchFrom == favoritesFilter;
        final id = clearFavorites ? 'c119' : 'c50';
        if (clearFavorites) {
          _stubChannels(liveTv, _numberedChannels(120, favorites: {118, 119}));
        } else {
          stubGroups(_numberedChannels(51, favorites: {50}), groups: {'c50': {'Local'}});
        }
        final pending = Completer<Map<String, dynamic>>();
        final replacementError = TimeoutException('current listings');
        var requests = 0;
        stubListings((ids, _) {
          if (ids.contains(id)) {
            if (++requests == 1) return pending.future;
            if (retryFails && requests == 2) throw replacementError;
          }
          return _listings(ids);
        });
        late LiveTvGuideViewModel vm;
        if (clearFavorites) {
          vm = await loadGuide(filter: favoritesFilter, query: 'Ch c118');
          await searchFor(vm, 'Ch $id');
          vm.setChannelQuery('');
        } else if (clearSearchFrom == all) {
          vm = await loadGuide(sortBy: ChannelSortBy.number);
          await searchFor(vm, 'Ch $id');
          await searchFor(vm, ''); // Opening Browse clears Search before the selection.
          vm.setFilter(GuideFilter.favorites);
        } else {
          vm = await loadGuide(sortBy: ChannelSortBy.number);
          vm.setFilter(GuideFilter.favorites);
          vm.setFilter(choice.$1, group: choice.$2);
          if (choice.$2 == null) vm.setChannelQuery('Ch $id');
          await pumpEventQueue();
        }
        expect(requests, 1);
        pending.completeError(TimeoutException('old listings'));
        await pumpEventQueue();
        expect(requests, 2);
        final expected = [if (clearFavorites) 'c118', id];
        expect(vm.hasProgramsFor(id), !retryFails);
        if (retryFails) {
          expectGuide(vm, choice, ids: expected, state: GuideState.error);
          expect(vm.error, same(replacementError));
          await vm.retry();
          expect(requests, 3);
        }
        expectGuide(vm, choice, ids: expected);
        expect(vm.programsForChannel(id).single.id, 'p-$id');
      });
    }
  }

  for (final complete in [false, true]) {
    testWidgets('carousel reuses live Guide rows (complete: $complete)', (tester) async {
      _stubChannels(liveTv, _numberedChannels(60));
      final requests = stubListings((ids, start) =>
          _listings(ids.where((id) => id != 'c0'), start: start));
      final guide = await loadGuide(now: () => firstWindow, windowStart: firstWindow);
      if (complete) await guide.loadMorePrograms();
      final channels = guide.surfingChannels;
      final snapshot = guide.snapshotListings(
        carouselInitialNeighborhood(channels, 25, guide.carouselInitialPreloadRadius),
      );
      await withWarm(warmAt(() => firstWindow), (warm) async {
        requests.clear();
        warm.tuned(channels, 'c25', index: 25, listings: snapshot);
        expect(warm.viewModel.nowNextForChannel('c25').now?.id, 'p-c25');
        expect(warm.viewModel.hasUnfilteredListingsFor('c0', at: firstWindow), isTrue);
        expect(warm.viewModel.unfilteredProgramsForChannel('c0'), isEmpty);
        await warm.ensureReady();
        expect(requests, complete ? isEmpty : hasLength(1));
        if (!complete) expect(requests.single, unorderedEquals(List.generate(10, (i) => 'c${50 + i}')));
      });
    });
  }

  for (final interrupted in [false, true]) {
    test('a current Guide snapshot replaces stale carousel recording badges (interrupted: $interrupted)', () async {
      _stubChannels(liveTv, _numberedChannels(2));
      var recording = false;
      var calls = 0;
      final pending = Completer<Map<String, dynamic>>();
      final requests = stubListings((ids, start) {
        if (++calls == 2 && interrupted) return pending.future;
        return {'Items': [
          for (final id in ids)
            {..._program('p-$id', id, start: start), if (recording) 'TimerId': 'timer'},
        ]};
      });
      final carousel = makeGuide(now: () => firstWindow);
      carousel.setCarouselTune(['c0', 'c1']);
      await carousel.load(initialChannelIds: ['c0', 'c1'], windowStart: firstWindow);
      expect(carousel.unfilteredProgramsForChannel('c0').single.hasTimer, isFalse);

      recording = true;
      notifyLiveTvRecordingsChanged();
      final refresh = interrupted ? carousel.reloadIfRecordingsChanged() : null;
      if (interrupted) await pumpEventQueue();
      final guide = await loadGuide(now: () => firstWindow, windowStart: firstWindow);
      final snapshot = guide.snapshotListings(['c0']);
      expect(snapshot, isNotNull);
      carousel.seedCarouselListings(snapshot);
      if (refresh != null) {
        pending.complete(_listings(['c0', 'c1'], start: firstWindow));
        await refresh;
      }
      expect(carousel.unfilteredProgramsForChannel('c0').single.hasTimer, isTrue);
      expect(carousel.unfilteredProgramsForChannel('c1').single.hasTimer, isFalse);

      final before = requests.length;
      await carousel.reloadIfRecordingsChanged();
      expect(requests, hasLength(before + 1));
      expect(requests.last, ['c0', 'c1']);
      expect(carousel.unfilteredProgramsForChannel('c1').single.hasTimer, isTrue);
    });
  }

  test('an older direct response cannot cancel a recording refresh', () async {
    _stubChannels(liveTv, _numberedChannels(1));
    final pending = Completer<Map<String, dynamic>>();
    var attempts = 0;
    stubListings((ids, start) => ++attempts == 2 ? pending.future : _listings(ids, start: start));
    final carousel = makeGuide(now: () => firstWindow);
    carousel.setCarouselTune(['c0']);
    await carousel.load(initialChannelIds: ['c0'], windowStart: firstWindow);
    final read = carousel.beginCarouselRead();
    final recordingRevision = liveTvRecordingRevision.value;
    notifyLiveTvRecordingsChanged();
    final refresh = carousel.reloadIfRecordingsChanged();
    await pumpEventQueue();
    carousel.cacheDirectCarouselListings('c0', _listings(['c0'], start: firstWindow),
        from: firstWindow, to: nextWindow, read: read, recordingRevision: recordingRevision);
    pending.complete({'Items': [{..._program('p-c0', 'c0', start: firstWindow), 'TimerId': 'timer'}]});
    await refresh;
    expect(carousel.unfilteredProgramsForChannel('c0').single.hasTimer, isTrue);
  });

  test('the first carousel batch cannot overwrite a newer direct response', () async {
    _stubChannels(liveTv, _numberedChannels(2));
    final pending = Completer<Map<String, dynamic>>();
    stubListings((ids, start) => pending.future);
    final carousel = makeGuide(now: () => firstWindow);
    carousel.setCarouselTune(['c0', 'c1']);
    final opening = carousel.load(initialChannelIds: ['c0', 'c1'], windowStart: firstWindow);
    await pumpEventQueue();
    expect(carousel.hasProgramsFor('c0'), isFalse);
    carousel.cacheDirectCarouselListings('c0', {
      'Items': [_program('fresh-c0', 'c0', start: firstWindow)],
    }, from: firstWindow, to: nextWindow, read: carousel.beginCarouselRead(),
        recordingRevision: liveTvRecordingRevision.value);
    pending.complete(_listings(['c0', 'c1'], start: firstWindow));
    await opening;
    expect(carousel.unfilteredProgramsForChannel('c0').single.id, 'fresh-c0');
    expect(carousel.unfilteredProgramsForChannel('c1').single.id, 'p-c1');
  });

  for (final initiallyEmpty in [false, true]) {
    test('direct carousel listings update the next boundary (empty: $initiallyEmpty)', () async {
      _stubChannels(liveTv, _numberedChannels(1));
      stubListings((_, _) => initiallyEmpty ? emptyPage : {
        'Items': [_span('old', 'c0', firstWindow, nextWindow)],
      });
      final carousel = makeGuide(now: () => firstWindow);
      carousel.setCarouselTune(['c0']);
      await carousel.load(initialChannelIds: ['c0'], windowStart: firstWindow);
      carousel.scheduleBoundaryRefresh();
      expect(carousel.boundaryDueAt?.toUtc(), initiallyEmpty ? null : nextWindow);
      final boundary = firstWindow.add(const Duration(seconds: 10));
      carousel.cacheDirectCarouselListings('c0', {
        'Items': [_span('fresh', 'c0', firstWindow, boundary)],
      }, from: firstWindow, to: nextWindow, read: carousel.beginCarouselRead(),
          recordingRevision: liveTvRecordingRevision.value);
      expect(carousel.boundaryDueAt?.toUtc(), boundary);
      carousel.cancelBoundaryRefresh();
    });
  }

  test('a pending boundary refresh cannot restore an evicted carousel row', () async {
    _stubChannels(liveTv, _numberedChannels(513));
    final pending = Completer<Map<String, dynamic>>();
    var holdRefresh = false;
    final requests = stubListings((ids, start) => holdRefresh && ids.singleOrNull == 'c0'
        ? pending.future : _listings(ids, start: start));
    final carousel = makeGuide(now: () => firstWindow);
    carousel.setCarouselTune(['c0']);
    await carousel.load(initialChannelIds: List.generate(512, (i) => 'c$i'), windowStart: firstWindow);
    holdRefresh = true;
    final refresh = carousel.handleBoundaryElapsed(forceRefresh: true);
    await pumpEventQueue();
    carousel.cacheDirectCarouselListings('c0', {
      'Items': [_program('fresh-c0', 'c0', start: firstWindow)],
    }, from: firstWindow, to: nextWindow, read: carousel.beginCarouselRead(),
        recordingRevision: liveTvRecordingRevision.value);
    carousel.setCarouselTune(['c511']);
    await carousel.ensureProgramsForChannels(['c512'], fromPlaybackLineup: true);
    expect(carousel.hasProgramsFor('c0'), isFalse);
    pending.complete(_listings(['c0'], start: firstWindow));
    await refresh;
    expect(carousel.hasProgramsFor('c0'), isFalse);
    holdRefresh = false;
    final beforeReturn = requests.length;
    carousel.setCarouselTune(['c0']);
    await carousel.ensureProgramsForChannels(['c0'], fromPlaybackLineup: true);
    expect(requests, hasLength(beforeReturn + 1));
    expect(requests.last, ['c0']);
    carousel.cancelBoundaryRefresh();
  });

  for (final directOlder in [false, true]) {
    for (final directCompletesFirst in [false, true]) {
      test('carousel preserves request order (direct older: $directOlder, completes first: $directCompletesFirst)', () async {
        _stubChannels(liveTv, _numberedChannels(2));
        final pending = Completer<Map<String, dynamic>>();
        var attempts = 0;
        stubListings((ids, start) => ++attempts == 2 ? pending.future : _listings(ids, start: start));
        final carousel = makeGuide(now: () => firstWindow);
        carousel.setCarouselTune(['c0', 'c1']);
        await carousel.load(initialChannelIds: ['c0', 'c1'], windowStart: firstWindow);
        final revision = liveTvRecordingRevision.value;
        var read = directOlder ? carousel.beginCarouselRead() : null;
        final refresh = carousel.replacePrograms(channelIds: ['c0', 'c1'], from: firstWindow, to: nextWindow);
        await pumpEventQueue();
        read ??= carousel.beginCarouselRead();
        Future<void> finishRefresh() async {
          pending.complete({'Items': [
            _program('p-c0', 'c0', start: firstWindow),
            _program('fresh-c1', 'c1', start: firstWindow),
          ]});
          await refresh;
        }
        if (!directCompletesFirst) await finishRefresh();
        carousel.cacheDirectCarouselListings('c0', emptyPage, from: firstWindow, to: nextWindow,
            read: read, recordingRevision: revision);
        if (directCompletesFirst) await finishRefresh();
        expect(carousel.unfilteredProgramsForChannel('c0'), directOlder ? isNotEmpty : isEmpty);
        expect(carousel.unfilteredProgramsForChannel('c1').single.id, 'fresh-c1');
      });
    }
  }

  test('pending carousel listings cannot overwrite a newer Guide snapshot', () async {
    _stubChannels(liveTv, _numberedChannels(2));
    final pending = Completer<Map<String, dynamic>>();
    var attempts = 0;
    final requests = stubListings((ids, start) {
      if (++attempts == 1) return pending.future;
      return {'Items': [for (final id in ids) {..._program('p-$id', id, start: start), 'TimerId': 'timer'}]};
    });
    final carousel = makeGuide(now: () => firstWindow);
    carousel.setCarouselTune(['c0', 'c1']);
    final opening = carousel.load(initialChannelIds: ['c0', 'c1'], windowStart: firstWindow);
    await pumpEventQueue();
    expect(requests, [['c0', 'c1']]);
    notifyLiveTvRecordingsChanged();
    final guide = await loadGuide(now: () => firstWindow, windowStart: firstWindow);
    carousel.seedCarouselListings(guide.snapshotListings(['c0']));
    pending.complete(_listings(['c0', 'c1'], start: firstWindow));
    await opening;
    expect(carousel.unfilteredProgramsForChannel('c0').single.hasTimer, isTrue);
    expect(carousel.hasProgramsFor('c1'), isFalse);
    await carousel.ensureProgramsForChannels(['c0', 'c1'], fromPlaybackLineup: true);
    expect(requests.last, ['c1']);
    expect(carousel.unfilteredProgramsForChannel('c1').single.hasTimer, isTrue);
  });

  for (final reason in ['window', 'recording', 'session', 'viewer', 'viewer before snapshot', 'category']) {
    testWidgets('carousel fetches listings when Guide cache cannot be used ($reason)', (tester) async {
      _stubChannels(liveTv, _numberedChannels(3));
      var now = firstWindow;
      final requests = stubListings((ids, start) => _listings(ids, start: start, sports: true));
      final guide = await loadGuide(
        now: () => firstWindow, windowStart: firstWindow,
        filter: reason == 'category' ? sportsFilter : all,
      );
      final channels = guide.surfingChannels;
      if (reason == 'viewer before snapshot') when(() => client.userId).thenReturn('other');
      final snapshot = guide.snapshotListings(channels.map((c) => c.id).toList());
      if (reason == 'window') now = now.add(const Duration(hours: 3));
      if (reason == 'recording') notifyLiveTvRecordingsChanged();
      if (reason == 'session') userDataSync.reset();
      if (reason == 'viewer') when(() => client.userId).thenReturn('other');
      await withWarm(warmAt(() => now), (warm) async {
        requests.clear();
        warm.tuned(channels, 'c0', listings: snapshot);
        await warm.ensureReady();
        expect(requests.single, unorderedEquals(['c0', 'c1', 'c2']));
      });
    });
  }

  testWidgets('initial carousel preload wraps without refetching small lineups or expanding refreshes', (tester) async {
    for (final count in [8, 30, 255, 256]) {
      final channels = _numberedChannels(count).map(GuideChannel.fromRawItem).toList();
      final requests = stubListings((_, _) => emptyPage);
      await withWarm(ChannelCarouselPrewarm(client), (warm) async {
        warm.tuned(channels, 'c0');
        await warm.ensureReady();
        final expected = {for (var i = -127; i <= 127; i++) channels[i % count].id};
        expect(requests.single, unorderedEquals(expected));
        await warm.viewModel.refreshCarouselPrograms();
        expect(requests.last, unorderedEquals(carouselNeighborhood(channels, 0)));
        expect(requests, hasLength(2));
      });
    }
  });

  for (final (type, radius, batchSize, lookahead) in [
    (ServerType.jellyfin, 127, 256, 120),
    (ServerType.emby, 127, 256, 120),
    (ServerType.plex, 4, 16, 8),
  ]) {
    testWidgets('carousel keeps ${type.name} preloads ahead in either direction', (tester) async {
      when(() => client.serverType).thenReturn(type);
      final channels = _numberedChannels(1024).map(GuideChannel.fromRawItem).toList();
      final first = radius > lookahead ? radius - lookahead : 1;
      final second = radius + batchSize - lookahead;
      for (final step in [-1, 1]) {
        final requests = stubListings((_, _) => emptyPage);
        await withWarm(ChannelCarouselPrewarm(client), (warm) async {
          warm.tuned(channels, 'c0');
          await warm.ensureReady();
          expect(requests.single, [
            for (var offset = -radius; offset <= radius; offset++)
              channels[offset % channels.length].id,
          ]);
          for (var offset = 1; offset <= second + 1; offset++) {
            final center = (step * offset) % channels.length;
            await warm.ensureVisibleChannels(
              carouselNeighborhood(channels, center),
              strip: (channels: channels, center: center),
            );
            expect(requests, hasLength(offset < first ? 1 : offset < second ? 2 : 3));
          }
          expect(requests.skip(1), [
            List.generate(batchSize, (i) => channels[(step * (radius + 1 + i)) % channels.length].id),
            List.generate(batchSize, (i) => channels[(step * (radius + 1 + batchSize + i)) % channels.length].id),
          ]);
        });
      }
    });
  }

  testWidgets('only cached tunes wait a second and rapid steps warm the final station', (tester) async {
    final channels = _numberedChannels(300).map(GuideChannel.fromRawItem).toList();
    final requests = stubListings((ids, start) => _listings(ids, start: start));
    final warm = ChannelCarouselPrewarm(client);
    warm.tuned(channels, 'c127');
    await tester.pump();
    expect(requests.single, List.generate(255, (i) => 'c$i'));
    warm.tuned(channels, 'c251');
    await tester.pump(const Duration(milliseconds: 500));
    warm.tuned(channels, 'c252');
    await tester.pump(const Duration(milliseconds: 999));
    expect(requests, hasLength(1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(requests.last, ['c255', 'c256']);
    warm.tuned(channels, 'c257');
    await tester.pump();
    expect(requests, hasLength(3));
    expect(requests.last, carouselNeighborhood(channels, 257));
    warm.dispose();
  });

  testWidgets('a tune finishes waiting before a pending neighbouring batch', (tester) async {
    final channels = _numberedChannels(300).map(GuideChannel.fromRawItem).toList();
    final first = Completer<void>();
    final neighbour = Completer<void>();
    final requests = stubListings((ids, start) async {
      await (ids.contains('c255') ? neighbour.future : first.future);
      return _listings(ids, start: start);
    });
    final warm = warmAt(() => firstWindow);
    try {
      warm.tuned(channels, 'c127');
      await tester.pump();
      var finished = false;
      unawaited(warm.tuned(channels, 'c128')!.then((_) => finished = true));
      first.complete();
      await tester.pump();
      expect(requests, [List.generate(255, (i) => 'c$i'), ['c255']]);
      expect(warm.viewModel.hasProgramsFor('c128'), isTrue);
      expect(warm.viewModel.hasProgramsFor('c255'), isFalse);
      expect(finished, isTrue);
    } finally {
      neighbour.complete();
      if (!first.isCompleted) first.complete();
      warm.dispose();
      await tester.pump();
    }
  });

  testWidgets('a cached tune catches up a superseded recording refresh', (tester) async {
    final channels = _numberedChannels(2).map(GuideChannel.fromRawItem).toList();
    final pending = Completer<Map<String, dynamic>>();
    var recording = false;
    var holdRefresh = false;
    Map<String, dynamic>? heldPage;
    final requests = stubListings((ids, start) {
      final page = {'Items': [
        for (final id in ids)
          {..._program('p-$id', id, start: start), if (recording) 'TimerId': 'timer'},
      ]};
      if (holdRefresh) {
        holdRefresh = false;
        heldPage = page;
        return pending.future;
      }
      return page;
    });
    await withWarm(ChannelCarouselPrewarm(client), (warm) async {
      warm.tuned(channels, 'c0');
      await tester.pump();
      recording = true;
      holdRefresh = true;
      notifyLiveTvRecordingsChanged();
      await tester.pump();
      expect(requests, hasLength(2));
      warm.tuned(channels, 'c1');
      pending.complete(heldPage!);
      await tester.pump();
      expect(warm.viewModel.unfilteredProgramsForChannel('c1').single.hasTimer, isFalse);
      await tester.pump(ChannelCarouselPrewarm.settleDelay);
      expect(requests, hasLength(3));
      expect(warm.viewModel.unfilteredProgramsForChannel('c1').single.hasTimer, isTrue);
    });
  });

  for (final outcome in ['recovers', 'fails again', 'switches group', 'disposed']) {
    testWidgets('carousel retries missing listings once after a group change ($outcome)', (tester) async {
      final rows = _numberedChannels(52);
      _stubChannels(liveTv, rows);
      final channels = rows.map(GuideChannel.fromRawItem).toList();
      var attempts = 0;
      final requests = stubListings((ids, start) {
        if (ids.contains('c51') && (++attempts == 1 || outcome == 'fails again')) {
          throw TimeoutException('group listings');
        }
        return _listings(ids, start: start);
      });
      final first = [channels.first];
      await withWarm(ChannelCarouselPrewarm(client), (warm) async {
        warm.tuned(first, 'c0');
        await tester.pump();
        warm.tuned([channels.last], 'c51');
        await tester.pump();
        expect(attempts, 1);
        expect(warm.viewModel.hasProgramsFor('c51'), isFalse);
        requests.clear();
        if (outcome == 'switches group') warm.tuned(first, 'c0');
        if (outcome == 'disposed') return;

        await tester.pump(ChannelCarouselPrewarm.settleDelay);
        await tester.pump(const Duration(minutes: 1));
        if (outcome == 'switches group') {
          expect(requests, isEmpty);
        } else {
          expect(requests, [['c51']]);
          expect(warm.viewModel.hasProgramsFor('c51'), outcome != 'fails again');
        }
      });
    });
  }

  for (final changeRecording in [false, true]) {
    testWidgets('cold carousel retry retains cards (recording change: $changeRecording)', (tester) async {
      final channels = _numberedChannels(12).map(GuideChannel.fromRawItem).toList();
      var attempts = 0;
      var recording = false;
      final requests = stubListings((ids, start) {
        if (++attempts == 1) throw TimeoutException('cold load');
        return {'Items': [
          if (changeRecording && ids.contains('c9'))
            {..._program('p9', 'c9', start: start), if (recording) 'TimerId': 'timer'},
        ]};
      });
      await withWarm(ChannelCarouselPrewarm(client), (warm) async {
        warm.tuned(channels, 'c4');
        await warm.ensureReady();
        await warm.ensureVisibleChannels(['c8', 'c9']);
        expect(warm.viewModel.hasProgramsFor('c9'), isTrue);
        if (changeRecording) {
          expect(warm.viewModel.unfilteredProgramsForChannel('c9').single.hasTimer, isFalse);
          recording = true;
          notifyLiveTvRecordingsChanged();
        }
        await tester.pump(ChannelCarouselPrewarm.settleDelay);
        expect(warm.viewModel.hasProgramsFor('c9'), isTrue);
        if (changeRecording) {
          expect(warm.viewModel.unfilteredProgramsForChannel('c9').single.hasTimer, isTrue);
        } else {
          expect(requests.last, unorderedEquals(['c10', 'c11', for (var i = 0; i < 8; i++) 'c$i']));
        }
      });
    });
  }

  for (final failAgain in [false, true]) {
    testWidgets('cold carousel recording recovery retains listings (fails again: $failAgain)', (tester) async {
      final channels = _numberedChannels(1).map(GuideChannel.fromRawItem).toList();
      var attempts = 0;
      final requests = stubListings((ids, start) {
        final attempt = ++attempts;
        if (attempt == 1) notifyLiveTvRecordingsChanged();
        if (attempt > 1 && attempt <= (failAgain ? 4 : 2)) {
          throw TimeoutException('recording refresh');
        }
        return {'Items': [
          {..._program('p0', 'c0', start: start), if (attempt > 1) 'TimerId': 'timer'},
        ]};
      });
      await withWarm(ChannelCarouselPrewarm(client), (warm) async {
        warm.tuned(channels, 'c0');
        await tester.pump();
        expect(warm.viewModel.hasProgramsFor('c0'), isTrue);
        expect(warm.viewModel.unfilteredProgramsForChannel('c0').single.hasTimer, !failAgain);
        expect(requests, [['c0'], ['c0'], ['c0']]);
        if (failAgain) {
          await tester.pump(LiveTvGuideViewModel.failureBackoff);
          expect(requests, hasLength(4));
          expect(warm.viewModel.unfilteredProgramsForChannel('c0').single.hasTimer, isFalse);
          await tester.pump(LiveTvGuideViewModel.failureBackoff);
          expect(requests, hasLength(5));
          expect(requests.last, ['c0']);
          expect(warm.viewModel.unfilteredProgramsForChannel('c0').single.hasTimer, isTrue);
        }
      });
    });
  }

  testWidgets('carousel publishes each loaded batch and retries only missing cards', (tester) async {
    final channels = _numberedChannels(512).map(GuideChannel.fromRawItem).toList();
    final warm = ChannelCarouselPrewarm(client);
    final vm = warm.viewModel;
    var published = false;
    vm.addListener(() => published = vm.hasProgramsFor('c510'));
    final requests = stubListings((ids, _) {
      if (ids.singleOrNull == 'c511') {
        throw TimeoutException('last batch');
      }
      return emptyPage;
    });
    try {
      warm.tuned(channels, 'c127');
      await tester.pump(ChannelCarouselPrewarm.settleDelay);
      await warm.ensureVisibleChannels(channels.skip(255).map((c) => c.id).toList());
      expect(requests.map((ids) => ids.length), [255, 256, 1]);
      expect(published, isTrue);
      expect(vm.hasProgramsFor('c511'), isFalse);
      final retried = stubListings((_, _) => emptyPage);
      await tester.pump(ChannelCarouselPrewarm.settleDelay);
      expect(retried, [['c511']]);
      expect(vm.hasProgramsFor('c511'), isTrue);

      // A later refresh must also keep its first batch when the next fails.
      var failRefresh = true;
      final refresh = stubListings((ids, start) {
        if (ids.contains('c511') && failRefresh) {
          failRefresh = false;
          throw TimeoutException('last refresh batch');
        }
        return _listings(ids, start: start);
      });
      await vm.refreshCarouselPrograms();
      expect(refresh.map((ids) => ids.length), [50, 50, 50, 50, 50, 16]);
      expect(vm.programsForChannel('c123').single.id, 'p-c123');
      expect(vm.hasProgramsFor('c511'), isTrue);
      expect(vm.programsForChannel('c511'), isEmpty);
      refresh.clear();
      await tester.pump(LiveTvGuideViewModel.failureBackoff);
      expect(refresh.expand((ids) => ids), contains('c511'));
      expect(vm.programsForChannel('c511').single.id, 'p-c511');
    } finally {
      warm.dispose();
    }
  });

  testWidgets('carousel retries a warm batch superseded by a programme boundary', (tester) async {
    final rows = _numberedChannels(52);
    _stubChannels(liveTv, rows);
    final channels = rows.map(GuideChannel.fromRawItem).toList();
    var now = firstWindow;
    final boundary = now.add(const Duration(seconds: 3));
    final pending = Completer<Map<String, dynamic>>();
    var lastRequests = 0;
    Map<String, dynamic> schedule(List<String> ids) => {
      'Items': [
        for (final id in ids)
          _span('p-$id', id, firstWindow.subtract(const Duration(minutes: 1)),
              now.isBefore(boundary) ? boundary : boundary.add(const Duration(minutes: 30))),
      ],
    };
    final requests = stubListings((ids, _) {
      if (ids.contains('c51') && ++lastRequests == 1) return pending.future;
      return schedule(ids);
    });
    Future<void> tick() async {
      now = now.add(ChannelCarouselPrewarm.settleDelay);
      await tester.pump(ChannelCarouselPrewarm.settleDelay);
    }
    await withWarm(warmAt(() => now), (warm) async {
      warm.tuned([channels[50]], 'c50');
      await tick();
      expect(warm.viewModel.boundaryDueAt?.isAtSameMomentAs(boundary), isTrue);
      warm.tuned(channels.skip(50).toList(), 'c51');
      await tick();
      expect(lastRequests, 1);
      expect(warm.viewModel.hasProgramsFor('c50'), isTrue);
      expect(warm.viewModel.hasProgramsFor('c51'), isFalse);
      // The scheduled boundary refresh retires the outstanding last batch.
      await tick();
      expect(requests, [['c50'], ['c51', 'c50'], ['c50']]);
      pending.complete(schedule(['c51', 'c50']));
      await tester.pump();
      expect(warm.viewModel.hasProgramsFor('c51'), isFalse);
      await tick();
      expect(lastRequests, 2, reason: 'the superseded batch should be retried');
      expect(requests.last, ['c51']);
      expect(warm.viewModel.hasProgramsFor('c51'), isTrue);
    });
  });

  for (final resetSession in [false, true]) {
    test('a targeted carousel reload clears listings after a viewer change (session reset: $resetSession)', () async {
      _stubChannels(liveTv, _numberedChannels(1));
      var title = 'old';
      final requests = stubListings((ids, start) => {'Items': [_program(title, 'c0', start: start)]});
      final carousel = makeGuide(now: () => firstWindow);
      carousel.setCarouselTune(['c0']);
      await carousel.load(initialChannelIds: ['c0'], windowStart: firstWindow);
      expect(carousel.unfilteredProgramsForChannel('c0').single.id, 'old');
      if (resetSession) {
        userDataSync.reset();
      } else {
        when(() => client.userId).thenReturn('next');
      }
      title = 'new';
      await carousel.load(initialChannelIds: ['c0'], windowStart: firstWindow);
      expect(requests, [['c0'], ['c0']]);
      expect(carousel.unfilteredProgramsForChannel('c0').single.id, 'new');
    });
  }

  test('the full Guide keeps pages beyond the carousel cache limit', () async {
    _stubChannels(liveTv, _numberedChannels(550));
    stubListings((ids, start) => _listings(ids, start: start));
    final vm = await loadGuide();
    for (var i = 1; i < 11; i++) {
      await vm.loadMorePrograms();
    }
    expect(vm.filteredChannels.where((c) => vm.programsForChannel(c.id).isNotEmpty), hasLength(550));
  });

  testWidgets('a retired carousel refresh failure preserves the new tune boundary', (tester) async {
    _stubChannels(liveTv, _numberedChannels(2));
    final pending = Completer<Map<String, dynamic>>();
    final boundary = firstWindow.add(const Duration(seconds: 10));
    var attempts = 0;
    stubListings((ids, _) {
      if (++attempts == 2) return pending.future;
      return {'Items': [
        _span('old', 'c0', firstWindow, nextWindow),
        _span('current', 'c1', firstWindow, boundary),
      ]};
    });
    final vm = makeGuide(now: () => firstWindow);
    vm.setCarouselTune(['c0']);
    await vm.load(initialChannelIds: ['c0', 'c1'], windowStart: firstWindow);
    final retired = vm.refreshCarouselPrograms();
    await tester.pump();
    vm.setCarouselTune(['c1']);
    vm.scheduleBoundaryRefresh();
    expect(vm.boundaryDueAt?.toUtc(), boundary);
    pending.completeError(TimeoutException('retired refresh'));
    await retired;
    expect(vm.boundaryDueAt?.toUtc(), boundary);
    vm.cancelBoundaryRefresh();
  });

  testWidgets('a pending carousel retry preserves an earlier tune boundary', (tester) async {
    _stubChannels(liveTv, _numberedChannels(2));
    final boundary = firstWindow.add(const Duration(seconds: 10));
    var now = firstWindow;
    var attempts = 0;
    final requests = stubListings((ids, _) {
      if (++attempts == 2) throw TimeoutException('refresh');
      return {'Items': [
        _span('old', 'c0', firstWindow, nextWindow),
        _span('current', 'c1', firstWindow, boundary),
        _span('next', 'c1', boundary, nextWindow),
      ]};
    });
    final vm = makeGuide(now: () => now);
    vm.setCarouselTune(['c0']);
    await vm.load(initialChannelIds: ['c0', 'c1'], windowStart: firstWindow);
    await vm.refreshCarouselPrograms();
    expect(vm.boundaryDueAt?.toUtc(), firstWindow.add(LiveTvGuideViewModel.failureBackoff));
    vm.setCarouselTune(['c1']);
    vm.scheduleBoundaryRefresh();
    expect(vm.boundaryDueAt?.toUtc(), boundary);

    now = boundary;
    await tester.pump(const Duration(seconds: 10));
    expect(requests, [['c0', 'c1'], ['c0'], ['c1']]);
    vm.cancelBoundaryRefresh();
  });

  testWidgets('direct carousel listings preserve a failed ordinary boundary retry', (tester) async {
    _stubChannels(liveTv, _numberedChannels(2));
    var now = firstWindow;
    final boundary = now.add(const Duration(seconds: 10));
    var attempts = 0;
    final requests = stubListings((ids, _) {
      if (++attempts == 2) throw TimeoutException('boundary');
      return {'Items': [
        _span('current', 'c0', firstWindow, nextWindow),
        _span(attempts == 1 ? 'ending' : 'recovered', 'c1', firstWindow, attempts == 1 ? boundary : nextWindow),
      ]};
    });
    final carousel = makeGuide(now: () => now);
    carousel.setCarouselTune(['c0', 'c1']);
    await carousel.load(initialChannelIds: ['c0', 'c1'], windowStart: firstWindow);
    carousel.scheduleBoundaryRefresh();
    now = boundary;
    await tester.pump(const Duration(seconds: 10));
    final due = now.add(LiveTvGuideViewModel.failureBackoff);
    expect(carousel.boundaryDueAt?.toUtc(), due);
    carousel.cacheDirectCarouselListings('c0', _listings(['c0'], start: firstWindow),
        from: firstWindow, to: nextWindow, read: carousel.beginCarouselRead(),
        recordingRevision: liveTvRecordingRevision.value);
    expect(carousel.boundaryDueAt?.toUtc(), due);
    now = due;
    await tester.pump(LiveTvGuideViewModel.failureBackoff);
    expect(requests, hasLength(3));
    expect(carousel.unfilteredProgramsForChannel('c1').single.id, 'recovered');
    carousel.cancelBoundaryRefresh();
  });

  testWidgets('a successful carousel refresh retires the pending forced retry', (tester) async {
    _stubChannels(liveTv, _numberedChannels(1));
    var now = firstWindow;
    final boundary = firstWindow.add(const Duration(minutes: 30));
    var attempts = 0;
    final requests = stubListings((ids, _) {
      if (++attempts == 2) throw TimeoutException('refresh');
      return {'Items': [_span('current', 'c0', firstWindow, boundary)]};
    });
    final carousel = makeGuide(now: () => now);
    carousel.setCarouselTune(['c0']);
    await carousel.load(initialChannelIds: ['c0'], windowStart: firstWindow);
    await carousel.refreshCarouselPrograms();
    final retry = firstWindow.add(LiveTvGuideViewModel.failureBackoff);
    expect(carousel.boundaryDueAt?.toUtc(), retry);
    now = firstWindow.add(const Duration(seconds: 10));
    await tester.pump(const Duration(seconds: 10));
    await carousel.refreshCarouselPrograms();
    expect(carousel.boundaryDueAt?.toUtc(), boundary);
    final remaining = retry.difference(now);
    now = retry;
    await tester.pump(remaining);
    expect(requests, hasLength(3));
    carousel.cancelBoundaryRefresh();
  });

  testWidgets('a superseded forced boundary refresh preserves its carousel retry', (tester) async {
    _stubChannels(liveTv, _numberedChannels(2));
    final pending = Completer<Map<String, dynamic>>();
    var now = firstWindow;
    var attempts = 0;
    final requests = stubListings((ids, _) {
      if (++attempts == 2) return pending.future;
      return {'Items': [for (final id in ids)
        {..._program('p-$id', id, start: firstWindow), if (attempts > 2) 'TimerId': 'timer'}]};
    });
    final carousel = makeGuide(now: () => now);
    carousel.setCarouselTune(['c0', 'c1']);
    await carousel.load(initialChannelIds: ['c0', 'c1'], windowStart: firstWindow);
    notifyLiveTvRecordingsChanged();
    final refresh = carousel.handleBoundaryElapsed(forceRefresh: true);
    await tester.pump();
    final guide = await loadGuide(now: () => now, windowStart: firstWindow);
    carousel.seedCarouselListings(guide.snapshotListings(['c1']));
    pending.complete(_listings(['c0', 'c1'], start: firstWindow));
    await refresh;
    expect(carousel.unfilteredProgramsForChannel('c0').single.hasTimer, isFalse);
    now = now.add(LiveTvGuideViewModel.failureBackoff);
    expect(carousel.boundaryDueAt?.toUtc(), now);
    await tester.pump(LiveTvGuideViewModel.failureBackoff);
    expect(requests, hasLength(4));
    expect(carousel.unfilteredProgramsForChannel('c0').single.hasTimer, isTrue);
    await carousel.reloadIfRecordingsChanged();
    expect(requests, hasLength(4));
    carousel.cancelBoundaryRefresh();
  });

  testWidgets('carousel refresh stays local after browsing 1000 stations', (tester) async {
    final channels = _numberedChannels(30000).map(GuideChannel.fromRawItem).toList();
    final end = firstWindow.add(const Duration(hours: 2));
    final requests = stubListings((ids, _) => {
      'Items': [for (final id in ids) _span('p-$id', id, firstWindow, end)],
    });
    var now = firstWindow;
    await withWarm(warmAt(() => now), (warm) async {
      warm.tuned(channels, 'c127');
      await tester.pump(ChannelCarouselPrewarm.settleDelay);
      expect(requests.single, List.generate(255, (i) => 'c$i'));
      final tuned = carouselNeighborhood(channels, 127);
      for (var center = 13; center < 999; center += 9) {
        await warm.ensureVisibleChannels(carouselNeighborhood(channels, center));
        // Revisit c100 before the oldest 512 stations leave the cache.
        if (center == 544) await warm.ensureVisibleChannels(['c100']);
      }
      final visible = carouselNeighborhood(channels, 995);
      await warm.ensureVisibleChannels(visible);
      final visited = requests.expand((ids) => ids).toSet();
      expect(visited, hasLength(1000));
      final cached = visited.where(warm.viewModel.hasProgramsFor);
      expect(cached, hasLength(512));
      expect(cached, containsAll([...tuned, ...visible, 'c100']));
      expect(warm.viewModel.programsForChannel('c101'), isEmpty);

      requests.clear();
      now = nextWindow;
      await tester.pump(const Duration(hours: 1));
      expect(requests, hasLength(1));
      expect(requests.single, unorderedEquals([...tuned, ...visible]));

      // A recent station skipped by the hourly refresh is still cached.
      await warm.ensureVisibleChannels(['c100']);
      expect(requests, hasLength(1));
      await warm.ensureVisibleChannels(['c100', 'c101']);
      expect(requests.last, ['c101']);
      notifyLiveTvRecordingsChanged();
      await tester.pump();
      expect(requests.last, unorderedEquals([...tuned, 'c100', 'c101']));
    });
  });

  testWidgets('carousel refresh skips the previous group after a tune', (tester) async {
    final rows = _numberedChannels(52);
    _stubChannels(liveTv, rows);
    final requests = stubListings((ids, start) => _listings(ids, start: start));
    final channels = rows.map(GuideChannel.fromRawItem).toList();
    const interval = Duration(seconds: 5);
    await withWarm(ChannelCarouselPrewarm(client, hourlyRefreshInterval: interval), (warm) async {
      warm.tuned(channels.take(50).toList(), 'c0');
      await tester.pump(ChannelCarouselPrewarm.settleDelay);
      warm.tuned(channels.skip(50).toList(), 'c50');
      await tester.pump(ChannelCarouselPrewarm.settleDelay);
      expect(requests.first, List.generate(50, (i) => 'c${(i + 25) % 50}'));
      requests.clear();
      await tester.pump(interval);
      notifyLiveTvRecordingsChanged();
      await tester.pump();
      await warm.viewModel.handleBoundaryElapsed(forceRefresh: true);
      const active = ['c50', 'c51'];
      expect(requests, [active, active, active]);

      // c0 missed the refresh. Switching back again reuses both cached rows.
      requests.clear();
      warm.tuned([channels.first, channels[50]], 'c0');
      await tester.pump(ChannelCarouselPrewarm.settleDelay);
      warm.tuned(channels.skip(50).toList(), 'c50');
      await tester.pump(ChannelCarouselPrewarm.settleDelay);
      expect(requests, [['c0', 'c50']]);
    });
  });

  test('group Retry refreshes the lineup after a viewer session change', () async {
    final api = stubGroups(_numberedChannels(51));
    when(() => api.getChannelGroups(userId: 'next')).thenAnswer((_) async =>
        ChannelGroupLineup(const {'new': {'Local'}}, channels: [_channel('new')]));
    final requests = failSecondPage();
    final vm = await loadGuide(filter: local);
    await vm.loadMorePrograms();
    expect(vm.state, GuideState.error);

    userDataSync.reset();
    when(() => client.userId).thenReturn('next');
    await vm.retry();

    expectGuide(vm, local, ids: ['new']);
    expect(requests.skip(1), [['c50'], ['new']]);
  });

  test('a synced favorite clears Retry only after all Favorites have listings', () async {
    stubGroups(_numberedChannels(3, favorites: {1}), groups: {'c0': {'Local'}});
    var attempts = 0;
    stubPages((ids, _) {
      if (ids.contains('c1') && ++attempts < 3) throw TimeoutException('favorite listings');
    });
    final vm = await loadGuide(filter: local, sortBy: ChannelSortBy.number);
    await selectFilter(vm, GuideFilter.favorites);
    expect(vm.state, GuideState.error);
    syncFavorite(vm, 'c2', true);
    await pumpEventQueue();
    expect(vm.hasProgramsFor('c1'), isFalse);
    expect(vm.state, GuideState.error);
    syncFavorite(vm, 'c2', false);
    await pumpEventQueue();
    expect(vm.hasProgramsFor('c1'), isTrue);
    expectGuide(vm, favoritesFilter, ids: ['c1']);
  });

  for (final previous in [local, sportsFilter]) {
    test('Favorites offers Retry from $previous for an uncached station', () async {
      stubGroups(_numberedChannels(2, favorites: {1}), groups: {'c0': {'Local'}});
      var favoriteRequests = 0;
      stubPages((ids, _) {
        if (ids.contains('c1') && ++favoriteRequests == 1) throw TimeoutException('favorite listings');
      });
      stubListings((_, _) => _listings(['c0'], sports: true), category: GuideFilter.sports);
      final vm = await loadGuide(filter: previous);
      expect(favoriteRequests, 0);

      await selectFilter(vm, GuideFilter.favorites);
      expect(vm.state, GuideState.error);
      await vm.retry();
      expectGuide(vm, favoritesFilter);
      expect(vm.programsForChannel('c1').single.id, 'p-c1');
      expect(favoriteRequests, 2);
    });
  }

  for (final choice in [favoritesFilter, local, all]) {
    final favorites = choice == favoritesFilter;
    test(
      favorites
          ? 'opening Favorites follows a live window move during the first request'
          : 'the opening group or Search follows a live window move ($choice)',
      () async {
        final channels = [for (final i in [1, 9]) _channel('c$i')..['Name'] = 'Channel $i'];
        final api = favorites ? null : stubGroups(channels, groups: {'c1': {'Local'}});
        if (favorites) {
          channels.first['UserData'] = {'IsFavorite': true};
          _stubChannels(liveTv, channels);
        }
        final next = firstWindow.add(const Duration(minutes: 30));
        final pending = Completer<void>();
        final windows = <DateTime>[];
        final requests = stubListings((ids, window) async {
          if (window == firstWindow) await pending.future;
          return _listings(ids, start: window);
        }, windows: windows);
        final (vm, opening) = await startGuide(choice,
            query: choice == all ? 'Channel 1' : null, windowStart: firstWindow);
        expect(vm.state, GuideState.ready);
        await vm.setWindowStart(next, livePosition: true);
        pending.complete();
        await opening;

        expectGuide(vm, choice);
        expect(windows, [firstWindow, next]);
        expect(requests, [['c1'], ['c1']]);
        expect(vm.programsForChannel('c1').single.startDate.toUtc(), next);
        if (api case final grouped?) {
          verify(() => grouped.getChannelGroups(userId: 'user')).called(1);
        }
      },
    );
  }

  test('Favorites First does not skip a promoted station in a named group', () async {
    stubGroups(_numberedChannels(120));
    final page = Completer<void>();
    final requests = stubPages((ids, n) => n == 2 && ids.contains('c50') ? page.future : null);
    final vm = await loadGuide(filter: local, sortBy: ChannelSortBy.favoritesFirst);
    final loading = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(requests[1], [for (var i = 50; i < 100; i++) 'c$i']);

    syncFavorite(vm, 'c119', true);
    page.complete();
    await loading;
    await pumpEventQueue();

    expect(vm.filterChoice, local);
    expect(vm.filteredChannels.first.id, 'c119');
    expect(vm.hasProgramsFor('c119'), isTrue);
  });
  for (final failOnOpen in [false, true]) {
    test(
      'Retry keeps the named group after a listings failure (on open: $failOnOpen)',
      () async {
        final api = _useGroupedApi(client);
        final channels = _numberedChannels(120);
        _stubChannels(api, channels);
        var discoveries = 0;
        when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async {
          if (++discoveries > 1) throw TimeoutException('group discovery');
          return ChannelGroupLineup(const {'c110': {'Local'}}, channels: failOnOpen ? channels : null);
        });
        var offline = true;
        stubListings((ids, start) {
          if (offline && ids.contains('c110')) throw TimeoutException('listings');
          return _listings(ids, start: start);
        });
        final vm = await loadGuide(filter: failOnOpen ? local : all);
        if (!failOnOpen) vm.setFilter(GuideFilter.all, group: 'Local');
        await pumpEventQueue();
        expectGuide(vm, local, state: GuideState.error);

        offline = false;
        final next = vm.windowStart.add(Duration(hours: failOnOpen ? 1 : 0));
        await vm.retry(windowStart: next);
        expectGuide(vm, local, ids: ['c110']);
        final listing = vm.programsForChannel('c110').single;
        expect(listing.id, 'p-c110');
        expect(listing.startDate.isAtSameMomentAs(next), isTrue);
        expect(discoveries, 1);
      },
    );
  }

  test('category Search does not request ordinary pages until cleared', () async {
    _stubChannels(liveTv, _numberedChannels(401));
    final requests = stubListings((ids, _) =>
        _listings(ids.where((id) => int.parse(id.substring(1)) < 24), sports: true), category: GuideFilter.sports);
    final vm = await loadGuide(filter: sportsFilter);
    await searchFor(vm, 'Ch c1');
    expect(vm.filteredChannels.map((row) => row.id), contains('c1'));

    await vm.loadMorePrograms();
    expect(requests.map((ids) => ids.first), ['c0']);
    await searchFor(vm, '');
    await vm.loadMorePrograms();
    expect(requests.map((ids) => ids.first), ['c0', 'c200', 'c400']);
  });

  // The first page fills the Guide before station 350 is requested by Search.
  List<List<String>> holdSportsSearch(Completer<Map<String, dynamic>> search, {bool holdRetries = false}) {
    _stubChannels(liveTv, _numberedChannels(400));
    var matches = 0;
    return stubListings((ids, _) {
      if (ids.singleOrNull == 'c350' && (++matches == 1 || holdRetries)) return search.future;
      return _listings(ids.take(30), sports: true);
    }, category: GuideFilter.sports);
  }

  for (final switchGroup in [false, true]) {
    test('clearing Search after sorting the opening Sports page (switch group: $switchGroup)', () async {
      stubGroups([_channel('b', number: '1'), _channel('a', number: '2')], groups: {'b': {'Local'}});
      final first = holdListings(GuideFilter.sports);
      final requests = stubListings((ids, _) => _listings(ids), category: GuideFilter.all);
      final (vm, opening) = await startGuide(sportsFilter, query: 'missing');
      vm.setSortBy(ChannelSortBy.name);
      if (switchGroup) vm.setFilter(GuideFilter.all, group: 'Local', clearSearch: true);
      first.complete(_listings(['a', 'b'], sports: true));
      await opening;

      if (switchGroup) {
        expect(requests, [['b']]);
        expectStation(vm, 'b');
      } else {
        expectGuide(vm, sportsFilter, ids: []);
        await searchFor(vm, '');
        expectGuide(vm, sportsFilter, ids: ['a', 'b']);
      }
    });
  }

  for (final editQuery in [false, true]) {
    test('sorting during the opening category search keeps the current match (edit: $editQuery)', () async {
      final pending = Completer<Map<String, dynamic>>();
      final requests = holdSportsSearch(pending, holdRetries: true);
      final targetedRequests = requests.where((ids) => ids.length == 1).map((ids) => ids.single);
      final (vm, opening) = await startGuide(sportsFilter, query: 'Ch c350');
      expect(vm.state, GuideState.loading);
      expect(targetedRequests, ['c350']);

      if (editQuery) vm.setChannelQuery('Ch c390');
      vm.setSortBy(ChannelSortBy.name);
      pending.complete(_listings(['c350'], sports: true));
      await opening;

      expectGuide(vm, sportsFilter, ids: [editQuery ? 'c390' : 'c350']);
      expect(vm.sortBy, ChannelSortBy.name);
      expect(targetedRequests, ['c350', if (editQuery) 'c390']);
    });
  }

  for (final (activating, clearSearch) in [
    (true, false),
    (true, true),
    (false, false),
  ]) {
    test(
      'sorting during a category search recovers (activating: $activating, cleared: $clearSearch)',
      () async {
        final heldSearch = Completer<Map<String, dynamic>>();
        final requests = holdSportsSearch(heldSearch);
        final vm = await loadGuide();
        vm.setFilter(GuideFilter.sports);
        if (!activating) await pumpEventQueue();
        await searchFor(vm, 'Ch c350');
        expect(requests, contains(equals(['c350'])));
        if (activating) expect(vm.state, GuideState.loading);
        if (clearSearch) vm.setChannelQuery('');
        vm.setSortBy(ChannelSortBy.name);
        await pumpEventQueue();
        heldSearch.complete(emptyPage);
        await pumpEventQueue();

        expect(vm.state, GuideState.ready);
        if (clearSearch) {
          expect(vm.filteredChannels.length, greaterThan(1));
        } else {
          expectStation(vm, 'c350');
        }
        if (!activating) expect(requests.skip(1), [['c350'], ['c350']]);
      },
    );
  }

  for (final filter in [GuideFilter.all, GuideFilter.favorites]) {
    test('leaving a stale Sports search loads ${filter.name}', () async {
      final favorites = filter == GuideFilter.favorites;
      final index = favorites ? 59 : 0;
      final target = 'c$index';
      _stubChannels(liveTv, _numberedChannels(index + 1, favorites: {index}));
      final next = firstDay.add(const Duration(minutes: 30));
      stubListings((ids, start) => {'Items': [
        if (start == next && ids.contains(target)) _program('new-listing', target, start: next),
      ]});
      final oldPage = holdListings(GuideFilter.sports, window: next);
      final vm = await loadGuide(filter: sportsFilter, windowStart: firstDay);
      await vm.setWindowStart(next);
      await searchFor(vm, 'Ch c0');
      expect(vm.state, GuideState.loading);

      vm.setFilter(filter, clearSearch: true);
      oldPage.completeError(TimeoutException('obsolete Sports search'));
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel(target).map((p) => p.id), ['new-listing']);
    });
  }

  test('a pending All Channels error cannot hide a loaded category', () async {
    stubGroups([_channel('c0'), _channel('c1')], groups: {'c0': {'Local'}});
    final allChannels = Completer<Map<String, dynamic>>();
    final requested = stubListings((ids, _) => ids.contains('c1') ? allChannels.future : emptyPage);
    stubListings((ids, _) => _listings(ids, sports: true), category: GuideFilter.sports);
    final vm = await loadGuide(filter: local);
    expect(vm.filteredChannels.single.id, 'c0');

    await selectFilter(vm, GuideFilter.all);
    await selectFilter(vm, GuideFilter.sports);
    expect(vm.state, GuideState.ready);

    expect(requested.expand((ids) => ids), contains('c1'));
    allChannels.completeError(Exception('All Channels offline'));
    await pumpEventQueue();

    expectGuide(vm, sportsFilter, ids: ['c0', 'c1']);
  });

  test('removing a searched favorite restarts a pending listing page', () async {
    _stubChannels(liveTv, _numberedChannels(120, allFavorites: true));
    stubUnfavorite('c0');
    final pendingPage = Completer<Map<String, dynamic>>();
    stubListings((ids, _) => ids.contains('c51') ? pendingPage.future : emptyPage);
    final vm = await loadGuide();
    await searchFor(vm, 'Ch');
    await selectFilter(vm, GuideFilter.favorites);
    final loading = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(vm.hasProgramsFor('c51'), isFalse);

    await vm.toggleChannelFavorite('c0');
    pendingPage.complete(emptyPage);
    await loading;
    await pumpEventQueue();
    await vm.loadMorePrograms();

    expect(vm.hasProgramsFor('c100'), isTrue);
  });

  for (final sync in [false, true]) {
    test('removing the last Favorites Search match clears Retry (sync: $sync)', () async {
      _stubChannels(liveTv, _numberedChannels(51));
      stubUnfavorite('c50');
      final failure = TimeoutException('missing favorite listings');
      stubListings((ids, _) => ids.contains('c50') ? throw failure : emptyPage);
      final vm = await loadGuide();
      vm.setFilter(GuideFilter.favorites);
      vm.setChannelQuery('Ch c50');
      syncFavorite(vm, 'c50', true);
      await pumpEventQueue();
      expect(vm.error, same(failure));

      if (sync) {
        syncFavorite(vm, 'c50', false);
      } else {
        await vm.toggleChannelFavorite('c50');
      }

      expectGuide(vm, favoritesFilter, ids: []);
      expect(vm.error, isNull);
    });
  }

  test('sorting during a searched date reload keeps the result', () async {
    _stubChannels(liveTv, _numberedChannels(400));
    final oldSearch = Completer<Map<String, dynamic>>();
    final newSearch = Completer<Map<String, dynamic>>();
    var searchRequests = 0;
    stubListings((ids, date) {
      if (date != nextDay || ids.singleOrNull != 'c350') return _listings(ids.take(25), start: date, sports: true);
      return ++searchRequests == 1 ? oldSearch.future : newSearch.future;
    }, category: GuideFilter.sports);
    final vm = await loadGuide(filter: sportsFilter, sortBy: ChannelSortBy.number, windowStart: firstDay);
    await searchFor(vm, 'Ch c350');
    expect(vm.filteredChannels.single.id, 'c350');

    final loading = vm.setDate(nextDay);
    await pumpEventQueue();
    expect(searchRequests, 1);
    vm.setSortBy(ChannelSortBy.name);
    oldSearch.complete(emptyPage);
    await loading;
    await pumpEventQueue();
    expect(vm.state, GuideState.loading);
    expect(searchRequests, 2);
    newSearch.complete(_listings(['c350'], start: nextDay, sports: true));
    await pumpEventQueue();

    expectGuide(vm, sportsFilter, ids: ['c350']);
    expect(vm.programsForChannel('c350').single.startDate, nextDay);
  });

  for (final oldPageFails in [false, true]) {
    test(
      'a date reload hands off from Sports to a channel group (fails: $oldPageFails)',
      () async {
        final api = stubGroups(_numberedChannels(2), groups: {'c0': {'Other'}, 'c1': {'Local'}});
        stubListings((ids, window) => _listings(ids, start: window));
        final sportsPage = holdListings(GuideFilter.sports, window: nextDay);
        final vm = await loadGuide(filter: sportsFilter, windowStart: firstDay);
        final reload = vm.setDate(nextDay);
        await pumpEventQueue();
        expect(vm.state, GuideState.loading);
        vm.setFilter(GuideFilter.all, group: 'Local', clearSearch: true);
        await pumpEventQueue();
        expect(vm.state, GuideState.ready);
        expect(vm.programsForChannel('c1').single.startDate, nextDay);

        if (oldPageFails) {
          sportsPage.completeError(TimeoutException('former Sports page'));
        } else {
          sportsPage.complete(_listings(['c0'], start: nextDay, sports: true));
        }
        await reload;

        expectGuide(vm, local, ids: ['c1']);
        expect(vm.programsForChannel('c1').single.startDate, nextDay);
        expect(vm.hasProgramsFor('c0'), isFalse);
        verify(() => api.getChannelGroups(userId: 'user')).called(1);
      },
    );
  }

  for (final (firstPageHasMatch, sortDuringResume) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    test(
      'clearing a partial category search resumes paging '
      '(earlier match: $firstPageHasMatch, sort: $sortDuringResume)',
      () async {
        _stubChannels(liveTv, _numberedChannels(401));
        var pageUnavailable = true;
        var held = false;
        final resumed = Completer<Map<String, dynamic>>();
        final ordinaryPages = <String>[];
        stubListings((ids, window) {
          if (window == firstDay && ids.singleOrNull == 'c400') throw TimeoutException('first search');
          if (window == nextDay && ids.length > 1) {
            ordinaryPages.add(ids.first);
            if (ids.first == 'c200' && pageUnavailable) throw TimeoutException('second Sports page');
            if (ids.first == 'c200' && sortDuringResume && !held) {
              held = true;
              return resumed.future;
            }
          }
          final matches = window == firstDay
              ? ids.where((id) => id != 'c400')
              : ids.where((id) => id == 'c200' || (firstPageHasMatch && id == 'c0'));
          return _listings(matches, start: window, sports: true);
        }, category: GuideFilter.sports);
        final vm = await loadGuide(filter: sportsFilter, windowStart: firstDay);
        await searchFor(vm, 'Ch c400');
        expect(vm.state, GuideState.error);
        await vm.retry(windowStart: nextDay);
        expect(vm.filteredChannels, isEmpty);
        expect(ordinaryPages, ['c0', 'c200']);

        pageUnavailable = false;
        await searchFor(vm, '');

        expect(ordinaryPages, ['c0', 'c200', 'c200']);
        if (sortDuringResume) {
          expect(vm.state, GuideState.loading);
          vm.setSortBy(ChannelSortBy.name);
          await pumpEventQueue();
          resumed.completeError(TimeoutException('previous sort'));
          await pumpEventQueue();
          expect(vm.state, GuideState.ready);
        }
        expect(vm.filteredChannels.map((c) => c.id), [if (firstPageHasMatch) 'c0', 'c200']);
      },
    );
  }

  for (final (initial, resume) in [(all, false), (sportsFilter, false), (sportsFilter, true)]) {
    for (final group in [true, false]) {
      test('a new ${group ? 'group' : 'Search'} recovers after $initial fails (resume: $resume)', () async {
        stubGroups(_numberedChannels(3), groups: {'c2': {'Local'}});
        for (final filter in [GuideFilter.all, GuideFilter.sports]) {
          stubListings((ids, _) {
            if (ids.length > 1) throw TimeoutException('page');
            return _listings(ids, sports: filter == GuideFilter.sports);
          }, category: filter);
        }
        final vm = await loadGuide(filter: initial, query: resume ? 'Ch c0' : null);
        if (resume) {
          expectStation(vm, 'c0');
          await searchFor(vm, '');
        }
        expect(vm.state, GuideState.error);

        if (group) {
          vm.setFilter(GuideFilter.all, group: 'Local');
        } else {
          vm.setChannelQuery('Ch c2');
        }
        await pumpEventQueue();
        expectGuide(vm, group ? local : initial);
        expectStation(vm, 'c2');
      });
    }
  }

  test('changing groups keeps a pending schedule page', () async {
    stubGroups([_channel('c1'), _channel('c2')], groups: {'c1': {'Local'}});
    final page = Completer<Map<String, dynamic>>();
    final windows = <DateTime>[];
    stubListings((_, start) => start == nextWindow
        ? page.future
        : {'Items': [_program('old', 'c1', start: firstWindow)]}, windows: windows);
    final vm = await loadGuide(windowStart: firstWindow);
    expect(vm.programsForChannel('c1').single.id, 'old');

    final move = vm.setWindowStart(nextWindow);
    vm.setFilter(GuideFilter.all, group: 'Local');
    page.complete({'Items': [_program('new', 'c1', start: nextWindow)]});
    await move;
    await pumpEventQueue();

    expectStation(vm, 'c1', programId: 'new');
    expect(windows.where((start) => start == nextWindow), hasLength(1));
  });

  test('Retry recovers an opening category failure with a new Search query', () async {
    _stubChannels(liveTv, _numberedChannels(201));
    var offline = true;
    stubListings((ids, _) => offline ? throw TimeoutException('first Sports page') : _listings(ids, sports: true),
        category: GuideFilter.sports);
    final vm = await loadGuide(filter: sportsFilter);
    expect(vm.state, GuideState.error);
    vm.setChannelQuery('Ch c200');
    offline = false;
    await vm.retry();

    expect(vm.state, GuideState.ready);
    expectStation(vm, 'c200');
  });

  for (final filter in [GuideFilter.all, GuideFilter.sports]) {
    test('a failed search keeps the query and $filter for Retry', () async {
      _stubChannels(liveTv, _numberedChannels(400));
      final sports = filter == GuideFilter.sports;
      final searchWindows = <DateTime>[];
      var offline = false;
      stubListings((ids, start) {
        if (ids.singleOrNull == 'c350') {
          searchWindows.add(start);
          if (offline) throw TimeoutException('search listings');
        }
        return _listings(ids.take(24), sports: sports);
      }, category: filter);
      final vm = await loadGuide();
      await selectFilter(vm, filter);
      expect(vm.hasProgramsFor('c350'), isFalse);
      offline = true;
      await searchFor(vm, 'Ch c350');
      expect(vm.state, GuideState.error);
      expect(vm.categorySearchPending, isFalse);
      if (!sports) expect(vm.filteredChannels.single.id, 'c350');

      offline = false;
      final window = vm.windowStart;
      await vm.retry();
      expectGuide(vm, (filter, null));
      expect(vm.windowStart, window);
      expect(searchWindows, [window, window]);
      expectStation(vm, 'c350');
    });
  }

  for (final filter in [GuideFilter.all, GuideFilter.favorites]) {
    test('Retry fetches only the failed $filter search page', () async {
      _stubChannels(liveTv, _numberedChannels(51, allFavorites: true)..add(_channel('other')));
      final requests = failSecondPage();
      final vm = await loadGuide(query: 'Ch c');
      await selectFilter(vm, filter);
      await vm.loadMorePrograms();
      expect(vm.state, GuideState.error);

      await vm.retry();
      expect(requests.skip(1), [['c50'], ['c50']]);
      expectGuide(vm, (filter, null));
      expect(vm.filteredChannels, hasLength(51));
      expect(vm.programsForChannel('c50').single.id, 'p-c50');
    });
  }

  test('Plex leaves out the genre filters its programs never carry', () {
    when(() => client.serverType).thenReturn(ServerType.plex);
    expect(
      LiveTvGuideViewModel(client).filters,
      isNot(
        anyOf(
          contains(GuideFilter.sports),
          contains(GuideFilter.news),
          contains(GuideFilter.kids),
        ),
      ),
    );

    for (final type in [ServerType.jellyfin, ServerType.emby]) {
      when(() => client.serverType).thenReturn(type);
      expect(LiveTvGuideViewModel(client).filters, GuideFilter.values);
    }
  });

  test('an empty lineup opens without a listings request', () async {
    _stubChannels(liveTv, []);
    final vm = await loadGuide();

    expectGuide(vm, all, ids: []);
    verifyNever(() => _guide(liveTv));
  });

  test('opening rows stay visible and the first page owns prefetch after sorting', () async {
    _stubChannels(liveTv, _numberedChannels(60));
    final first = Completer<void>();
    final requests = holdFirstPage(first);
    final (vm, opening) = await startGuide(all);
    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels, hasLength(60));
    expect(vm.hasProgramsFor('c0'), isFalse);

    await vm.loadMorePrograms();
    vm.setSortBy(ChannelSortBy.name);
    await pumpEventQueue();
    expect(requests, hasLength(1));

    first.complete();
    await opening;
    expect(vm.programsHighWater, 50);
    expect(requests, hasLength(2));
    expect(requests.last, vm.filteredChannels.take(50).map((c) => c.id));
  });

  test('load() fetches only the first batch; loadMorePrograms() paginates the rest', () async {
    // 120 channels → batches of 50 (never one giant all-channels request).
    final channels = List.generate(120, (i) => _channel('c$i'));
    when(
      () => liveTv.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
        addCurrentProgram: any(named: 'addCurrentProgram'),
      ),
    ).thenAnswer((_) async => {'Items': channels});

    final vm = LiveTvGuideViewModel(client);
    await vm.load();

    // The guide fetches programs itself, so the channel list asks the server to
    // skip the current program of every channel.
    verify(
      () => liveTv.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
        addCurrentProgram: false,
      ),
    ).called(1);

    // Initial load requested exactly one batch of 50 channels, not all 120.
    final captured = verify(
      () => liveTv.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: captureAny(named: 'channelIds'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        userId: any(named: 'userId'),
      ),
    ).captured;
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

  test('larger Guide pages preserve targeted batches and refresh the loaded pages', () async {
    _stubChannels(liveTv, _numberedChannels(1132));
    final requests = stubListings((ids, start) => _listings(ids, start: start));
    final vm = LiveTvGuideViewModel(client, guidePageSize: 512, now: () => firstWindow);
    addTearDown(vm.dispose);
    await vm.load(windowStart: firstWindow);
    expect(requests.map((ids) => ids.length), [512]);
    expect(vm.programsHighWater, 512);
    await vm.loadMorePrograms();
    expect(requests.map((ids) => ids.length), [512, 512]);
    expect(vm.programsHighWater, 1024);

    requests.clear();
    await vm.setWindowStart(nextWindow);
    expect(requests.map((ids) => ids.length), [512, 512]);
    requests.clear();
    await vm.recordingChanged();
    expect(requests.map((ids) => ids.length), [512, 512]);

    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    requests.clear();
    await vm.setWindowStart(firstWindow);
    expect(requests.map((ids) => ids.length), [512, 512]);
    requests.clear();
    await vm.recordingChanged();
    expect(requests.map((ids) => ids.length), [512, 512]);

    requests.clear();
    await vm.ensureProgramsForChannels(List.generate(51, (i) => 'c${1024 + i}'));
    expect(requests.map((ids) => ids.length), [50, 1]);
  });

  test('a stale response for a superseded window is discarded', () async {
    final pending = <Completer<Map<String, dynamic>>>[];
    when(
      () => liveTv.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: any(named: 'channelIds'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        userId: any(named: 'userId'),
      ),
    ).thenAnswer((_) {
      final completer = Completer<Map<String, dynamic>>();
      pending.add(completer);
      return completer.future;
    });

    final vm = LiveTvGuideViewModel(client);
    final early = DateTime(2026, 9, 9, 20);
    final later = early.add(const Duration(hours: 3));

    final superseded = vm.replacePrograms(
      channelIds: const ['c1'],
      from: early,
      to: later,
    );
    await pumpEventQueue();
    final current = vm.replacePrograms(
      channelIds: const ['c1'],
      from: later,
      to: later.add(const Duration(hours: 3)),
    );
    await pumpEventQueue();

    expect(pending.length, 2);
    pending[1].complete({
      'Items': [_program('current', 'c1', start: later)],
    });
    await current;
    // The first window's reply lands last and must not overwrite the second.
    pending[0].complete({
      'Items': [_program('stale', 'c1', start: early)],
    });
    await superseded;

    expect(vm.programsForChannel('c1').map((p) => p.id), ['current']);
  });

  test('a stale lazy batch cannot merge into a reloaded window', () async {
    when(
      () => liveTv.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
        addCurrentProgram: any(named: 'addCurrentProgram'),
      ),
    ).thenAnswer(
      (_) async => {
        'Items': [_channel('c1')],
      },
    );
    final pending = <Completer<Map<String, dynamic>>>[];
    when(
      () => liveTv.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: any(named: 'channelIds'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        userId: any(named: 'userId'),
      ),
    ).thenAnswer((_) {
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
    when(
      () => liveTv.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
        addCurrentProgram: any(named: 'addCurrentProgram'),
      ),
    ).thenAnswer(
      (_) async => {
        'Items': [_channel('c0'), _channel('c1')],
      },
    );

    final start = DateTime(2026, 9, 9, 20);
    void stubGuide(String prefix) {
      when(
        () => liveTv.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((invocation) async {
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
    when(
      () => liveTv.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
        addCurrentProgram: any(named: 'addCurrentProgram'),
      ),
    ).thenAnswer((_) async => {'Items': channels});

    final vm = LiveTvGuideViewModel(client);
    await vm.load(initialChannelIds: const ['c7', 'c9']);

    final captured = verify(
      () => liveTv.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: captureAny(named: 'channelIds'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        userId: any(named: 'userId'),
      ),
    ).captured;
    expect(captured.length, 1);
    expect(captured.single, ['c7', 'c9']);
    // The ordered scroll prefix is untouched by a targeted open.
    expect(vm.programsHighWater, 0);
  });

  test('a window move during searched re-entry waits for the new lineup', () async {
    final next = nextWindow.add(const Duration(minutes: 30));
    var clock = firstWindow;
    _stubChannels(liveTv, [_channel('c0')]);
    final windows = <DateTime>[];
    final requests = stubListings((ids, start) => _listings(ids, sports: true, start: start), windows: windows);
    final vm = await loadGuide(now: () => clock, filter: sportsFilter, query: 'Ch', windowStart: firstWindow);
    windows.clear();
    requests.clear();

    final lineup = Completer<Map<String, dynamic>>();
    when(() => liveTv.getChannels(
      sortBy: any(named: 'sortBy'),
      sortOrder: any(named: 'sortOrder'),
      fields: any(named: 'fields'),
      enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
      userId: 'user',
      addCurrentProgram: false,
    )).thenAnswer((_) => lineup.future);
    clock = nextWindow;
    final reentry = vm.reloadIfStale(windowStart: nextWindow);
    await pumpEventQueue();
    await vm.setWindowStart(next, livePosition: true);
    final earlyRequests = List.of(requests);
    lineup.complete({'Items': [_channel('c9')]});
    await reentry;

    expect(earlyRequests, isEmpty);
    expect(windows, everyElement(next));
    expect(requests.expand((ids) => ids).toSet(), {'c9'});
    expect(vm.filteredChannels.single.id, 'c9');
  });

  test('leaving an early-visible opening page preserves the live re-entry reload', () async {
    _stubChannels(liveTv, [_channel('c0')]);
    final first = Completer<Map<String, dynamic>>();
    final later = Completer<Map<String, dynamic>>();
    final windows = <DateTime>[];
    stubListings((ids, start) {
      if (!first.isCompleted) return first.future;
      if (!later.isCompleted) return later.future;
      return _listings(ids, start: start);
    }, windows: windows);
    final vm = makeGuide(now: () => firstWindow);
    final opening = vm.load(windowStart: firstWindow);
    await pumpEventQueue();
    expect(vm.showingChannelsWhileLoading, isTrue);
    await vm.setWindowStart(nextWindow);
    first.complete(_listings(['c0'], start: firstWindow));
    await pumpEventQueue();
    expect(windows, [firstWindow, nextWindow]);
    vm.resetWindowOnExit(windowStart: firstWindow);
    later.complete(_listings(['c0'], start: nextWindow));
    await opening;
    await vm.reloadIfStale(windowStart: firstWindow);
    expect(windows, [firstWindow, nextWindow, firstWindow]);
  });

  test('moving the live window replaces a pending first category page', () async {
    _stubChannels(liveTv, [_channel('c0')]);
    final oldPage = Completer<Map<String, dynamic>>();
    final nextPage = Completer<Map<String, dynamic>>();
    final starts = <DateTime>[];
    stubListings((_, date) => date == firstWindow ? oldPage.future : nextPage.future,
        category: GuideFilter.sports, windows: starts);
    final (vm, opening) = await startGuide(sportsFilter, windowStart: firstWindow);
    expect(starts, [firstWindow]);

    final moving = vm.setWindowStart(nextWindow, livePosition: true);
    await pumpEventQueue();
    expect(starts, [firstWindow, nextWindow]);
    oldPage.complete(_listings(['c0'], sports: true, start: firstWindow));
    await opening;
    expect(vm.state, GuideState.loading);
    nextPage.complete(_listings(['c0'], sports: true, start: nextWindow));
    await moving;

    expectGuide(vm, sportsFilter, ids: ['c0']);
    expect(vm.programsForChannel('c0').single.startDate.toUtc(), nextWindow);
  });

  test(
    'moving the window replaces loaded rows without a loading state',
    () async {
      when(
        () => liveTv.getChannels(
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
          addCurrentProgram: any(named: 'addCurrentProgram'),
        ),
      ).thenAnswer(
        (_) async => {
          'Items': [_channel('c0')],
        },
      );

      final firstStart = DateTime(2026, 9, 9, 20);
      final secondStart = firstStart.add(const Duration(minutes: 30));
      final replacement = Completer<Map<String, dynamic>>();
      var call = 0;
      when(
        () => liveTv.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((_) {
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
      expect(vm.windowStart, secondStart);
      expect(vm.programsForChannel('c0').single.id, 'old');

      replacement.complete({
        'Items': [_program('new', 'c0', start: secondStart)],
      });
      await moving;
      expect(vm.programsForChannel('c0').single.id, 'new');
    },
  );

  group('program-end boundary refresh', () {
    final base = DateTime.now();
    late DateTime clock;
    late int guideCalls;
    late List<Map<String, dynamic>> items;
    late List<DateTime> requestedFrom;
    late List<DateTime> requestedTo;
    late List<List<String>> requestedChannelIds;
    late bool guideThrows;

    DateTime at(int minutes) => base.add(Duration(minutes: minutes));

    setUp(() {
      clock = base;
      guideCalls = 0;
      guideThrows = false;
      items = <Map<String, dynamic>>[];
      requestedFrom = <DateTime>[];
      requestedTo = <DateTime>[];
      requestedChannelIds = <List<String>>[];

      when(
        () => liveTv.getChannels(
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
          addCurrentProgram: any(named: 'addCurrentProgram'),
        ),
      ).thenAnswer(
        (_) async => {
          'Items': [_channel('c0')],
        },
      );

      when(
        () => liveTv.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((invocation) async {
        guideCalls++;
        requestedFrom.add(invocation.namedArguments[#startDate] as DateTime);
        requestedTo.add(invocation.namedArguments[#endDate] as DateTime);
        requestedChannelIds.add(
          List<String>.from(
            invocation.namedArguments[#channelIds] as List<String>,
          ),
        );
        if (guideThrows) throw StateError('guide unavailable');
        return {'Items': List<Map<String, dynamic>>.from(items)};
      });
    });

    // A retained ended program plus one airing program. The schedule stops at
    // at(30), so a refresh past that boundary genuinely needs extending.
    void seedLapsingSchedule() {
      items = [
        _span('ended', 'c0', at(-90), at(-60)),
        _span('airing', 'c0', at(-60), at(30)),
      ];
    }

    test('the boundary is the next future end, not the retained minimum', () {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      return vm.load().then((_) {
        vm.scheduleBoundaryRefresh();
        // at(-60) is retained by the back-slice and must never be selected.
        expect(vm.boundaryDueAt, at(30));
        vm.cancelBoundaryRefresh();
      });
    });

    test(
      'a cached future start promotes without a future-guide reload',
      () async {
        items = [_span('upcoming', 'c0', at(30), at(60))];
        final vm = LiveTvGuideViewModel(client, now: () => clock);
        await vm.load(windowStart: at(90), livePosition: false);

        vm.scheduleBoundaryRefresh();
        expect(vm.boundaryDueAt, at(30));

        clock = at(31);
        await vm.handleBoundaryElapsed();

        expect(guideCalls, 1);
        expect(vm.boundaryDueAt, at(60));
        vm.cancelBoundaryRefresh();
      },
    );

    test('an elapsed boundary refreshes exactly once, not in a loop', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();
      vm.scheduleBoundaryRefresh();
      expect(guideCalls, 1);

      clock = at(31);
      await vm.handleBoundaryElapsed();
      await pumpEventQueue();

      // The server returns the same retained programs. One request, no storm.
      expect(guideCalls, 2);
      expect(vm.programsForChannel('c0').map((p) => p.id), ['ended', 'airing']);
      // Both past boundaries are processed, so neither can be selected again.
      expect(vm.nextBoundaryAt, isNull);
      vm.cancelBoundaryRefresh();
    });

    test('no newer coverage arms the retry delay', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();
      vm.scheduleBoundaryRefresh();

      clock = at(31);
      await vm.handleBoundaryElapsed();

      expect(
        vm.boundaryDueAt,
        at(31).add(LiveTvGuideViewModel.noNewCoverageRetry),
      );
      vm.cancelBoundaryRefresh();
    });

    test('a retry does not replace an earlier programme boundary armed by the Guide', () async {
      _stubChannels(liveTv, [_channel('c0'), _channel('c1')]);
      items = [
        _span('ending', 'c0', at(0), at(30)),
        _span('airing', 'c1', at(0), at(32)),
        _span('next', 'c1', at(32), at(90)),
      ];
      final vm = makeGuide(now: () => clock);
      await vm.load();
      vm.addListener(vm.scheduleBoundaryRefresh);
      vm.scheduleBoundaryRefresh();
      clock = at(31);
      await vm.handleBoundaryElapsed();
      expect(vm.boundaryDueAt, at(32));
      vm.cancelBoundaryRefresh();
    });

    test('a cached next program promotes with no request', () async {
      items = [
        _span('ended', 'c0', at(-90), at(-60)),
        _span('airing', 'c0', at(-60), at(30)),
        _span('next', 'c0', at(30), at(90)),
      ];
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();
      vm.scheduleBoundaryRefresh();
      expect(guideCalls, 1);

      clock = at(31);
      await vm.handleBoundaryElapsed();

      expect(guideCalls, 1);
      expect(vm.boundaryDueAt, at(90));
      vm.cancelBoundaryRefresh();
    });

    test(
      'boundary refresh preserves the viewport and covers live horizon',
      () async {
        seedLapsingSchedule();
        final vm = LiveTvGuideViewModel(client, now: () => clock);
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
        vm.cancelBoundaryRefresh();
      },
    );

    test('carousel boundary refresh stays near live after six hours', () async {
      seedLapsingSchedule();
      final warm = warmAt(() => clock);
      addTearDown(warm.dispose);
      warm.tuned([GuideChannel.fromRawItem(_channel('c0'))], 'c0');
      await warm.ensureReady();

      clock = at(360);
      items = [_span('live', 'c0', at(300), at(390))];
      await warm.viewModel.handleBoundaryElapsed();
      expect(guideCalls, 2);
      expect(requestedFrom.last, at(345));
      expect(requestedTo.last, at(510));
      expect(warm.viewModel.nowNextForChannel('c0').now?.id, 'live');
    });

    test('revisiting a station whose last programme ended loads it on demand', () async {
      final vm = makeGuide(now: () => clock);
      vm.setCarouselTune(['c0']);
      items = [_span('long', 'c0', at(-10), at(90)), _span('short', 'c1', at(0), at(20))];
      await vm.load(initialChannelIds: ['c0', 'c1']);
      vm.setVisibleCarouselChannels(['c1']);
      expect(vm.nextBoundaryAt, at(20));
      vm.setVisibleCarouselChannels(const []);
      expect(vm.nextBoundaryAt, at(90));

      clock = at(30);
      items = [_span('next', 'c1', at(20), at(60))];
      vm.setVisibleCarouselChannels(['c1']);
      await vm.ensureProgramsForChannels(['c1'], fromPlaybackLineup: true);
      expect(requestedChannelIds.last, ['c1']);
      expect(vm.nowNextForChannel('c1').now?.id, 'next');
    });

    test(
      'rolling refresh reanchors beyond cached coverage in one bounded window',
      () async {
        when(
          () => liveTv.getChannels(
            sortBy: any(named: 'sortBy'),
            sortOrder: any(named: 'sortOrder'),
            fields: any(named: 'fields'),
            enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
            userId: any(named: 'userId'),
            addCurrentProgram: any(named: 'addCurrentProgram'),
          ),
        ).thenAnswer(
          (_) async => {
            'Items': [_channel('c0'), _channel('c1')],
          },
        );
        items = [
          _span('old-0', 'c0', at(-60), at(30)),
          _span('old-1', 'c1', at(-60), at(30)),
        ];
        final vm = LiveTvGuideViewModel(client, now: () => clock);
        await vm.load();

        // The cache ends before the current clock. Staleness is coverage-based.
        clock = at(45);
        items = [
          _span('new-0', 'c0', at(35), at(90)),
          _span('new-1', 'c1', at(35), at(90)),
        ];
        await vm.refreshCarouselPrograms();

        expect(guideCalls, 2);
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
        vm.cancelBoundaryRefresh();
      },
    );

    test('overlapping rolling refresh calls share one request', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();

      final reply = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv)).thenAnswer((_) {
        guideCalls++;
        return reply.future;
      });

      final first = vm.refreshCarouselPrograms();
      await pumpEventQueue();
      final second = vm.refreshCarouselPrograms();

      expect(second, same(first));
      expect(guideCalls, 2);
      reply.complete({
        'Items': [_span('new', 'c0', at(-10), at(90))],
      });
      await Future.wait([first, second]);

      expect(vm.programsForChannel('c0').single.id, 'new');
      vm.cancelBoundaryRefresh();
    });

    test('a superseding replacement rejects a stale rolling reply', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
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
      vm.cancelBoundaryRefresh();
    });

    test('a failed rolling refresh preserves the existing cache', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();

      guideThrows = true;
      await vm.refreshCarouselPrograms();

      expect(vm.programsForChannel('c0').map((p) => p.id), ['ended', 'airing']);
      expect(vm.boundaryDueAt, clock.add(LiveTvGuideViewModel.failureBackoff));
      vm.cancelBoundaryRefresh();
    });

    test('a disposed view model ignores a rolling refresh request', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();
      clearInteractions(liveTv);

      vm.dispose();
      await vm.refreshCarouselPrograms();

      verifyNever(
        () => liveTv.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      );
    });

    test('a failed refresh backs off and keeps the data', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();
      vm.scheduleBoundaryRefresh();

      clock = at(31);
      guideThrows = true;
      await vm.handleBoundaryElapsed();

      expect(vm.programsForChannel('c0').map((p) => p.id), ['ended', 'airing']);
      expect(vm.boundaryDueAt, at(31).add(LiveTvGuideViewModel.failureBackoff));
      vm.cancelBoundaryRefresh();
    });

    test('a boundary passed while suspended refreshes on resume', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();
      vm.scheduleBoundaryRefresh();

      // The timer couldn't fire while the app was suspended.
      clock = at(45);
      vm.scheduleBoundaryRefresh();
      await pumpEventQueue();

      expect(guideCalls, 2);
      vm.cancelBoundaryRefresh();
    });

    test('an empty schedule arms no timer', () async {
      items = <Map<String, dynamic>>[];
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();
      vm.scheduleBoundaryRefresh();

      expect(vm.boundaryDueAt, isNull);
      expect(guideCalls, 1);
    });

    test('an all-expired schedule refreshes immediately once', () async {
      items = [_span('expired', 'c0', at(-90), at(-30))];
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      await vm.load();

      vm.scheduleBoundaryRefresh();
      await pumpEventQueue();

      expect(guideCalls, 2);
      expect(
        vm.boundaryDueAt,
        clock.add(LiveTvGuideViewModel.noNewCoverageRetry),
      );
      vm.cancelBoundaryRefresh();
    });
  });

  group('re-entry and exit', () {
    setUp(() {
      when(
        () => liveTv.getChannels(
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
          addCurrentProgram: any(named: 'addCurrentProgram'),
        ),
      ).thenAnswer(
        (_) async => {
          'Items': [_channel('c0')],
        },
      );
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

        verify(
          () => liveTv.getGuide(
            startDate: any(named: 'startDate'),
            endDate: any(named: 'endDate'),
            channelIds: any(named: 'channelIds'),
            fields: any(named: 'fields'),
            enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
            enableImages: any(named: 'enableImages'),
            enableUserData: any(named: 'enableUserData'),
            userId: any(named: 'userId'),
          ),
        ).called(1);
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

      verifyNever(
        () => liveTv.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      );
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

      verify(
        () => liveTv.getGuide(
          startDate: liveStart,
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).called(1);
    });
  });

  group('recording defaults carry the program id', () {
    setUp(() {
      when(
        () => liveTv.getChannels(
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
          addCurrentProgram: any(named: 'addCurrentProgram'),
        ),
      ).thenAnswer(
        (_) async => {
          'Items': [_channel('c0')],
        },
      );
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
      when(
        () => liveTv.getChannels(
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
          addCurrentProgram: any(named: 'addCurrentProgram'),
        ),
      ).thenAnswer((_) async => {'Items': channels});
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

  for (final sync in [false, true]) {
    test('favouriting during initial Guide paging loads the promoted station (sync: $sync)', () async {
      _stubChannels(liveTv, _numberedChannels(600));
      final library = _MockUserLibraryApi();
      when(() => client.userLibraryApi).thenReturn(library);
      when(() => library.markFavorite('c550')).thenAnswer((_) async {});
      final first = Completer<void>();
      final requests = holdFirstPage(first);
      final vm = LiveTvGuideViewModel(client, initialSortBy: ChannelSortBy.favoritesFirst, guidePageSize: 512);
      addTearDown(vm.dispose);
      final opening = vm.load();
      await pumpEventQueue();
      expect(vm.showingChannelsWhileLoading, isTrue);
      if (sync) {
        syncFavorite(vm, 'c550', true);
      } else {
        await vm.toggleChannelFavorite('c550');
      }
      expect(vm.filteredChannels.first.id, 'c550');
      first.complete();
      await opening;
      expect(vm.hasProgramsFor('c550'), isTrue);
      expect(requests.last, ['c550']);
    });
  }

  test('synced favourites follow channel IDs across Guide reorders and rollback', () async {
    _stubChannels(liveTv, [_channel('a', number: '2'), _channel('b', number: '1')]);
    final vm = await loadGuide(sortBy: ChannelSortBy.name);
    userDataSync.addListener(vm.syncChannelUserData);
    addTearDown(() => userDataSync.removeListener(vm.syncChannelUserData));
    vm.setSortBy(ChannelSortBy.favoritesFirst);
    final original = vm.filteredChannels;
    userDataSync.requestFavorite('a', true);
    expect(vm.filteredChannels.first.id, 'a');
    expect(original.last.isFavorite, isFalse);
    userDataSync.failFavoriteChange('a');
    expect(vm.filteredChannels.first.id, 'b');
    expect(vm.channelForId('a')!.isFavorite, isFalse);
    userDataSync.publishAll({
      'a': {'IsFavorite': true},
      'b': {'IsFavorite': true},
    });
    expect(vm.filteredChannels.every((c) => c.isFavorite), isTrue);
  });

  test('channel favorites follow user-data updates and the favorites filter', () async {
    _stubChannels(liveTv, [_channel('c1'), _channel('c2')]);
    final vm = LiveTvGuideViewModel(client);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    expect(vm.filteredChannels, isEmpty);

    userDataSync.publish('c2', {'IsFavorite': true});
    vm.syncChannelUserData();
    expect(vm.filteredChannels.map((channel) => channel.id), ['c2']);
    userDataSync.publish('c2', {'IsFavorite': false});
    vm.syncChannelUserData();
    expect(vm.filteredChannels, isEmpty);
    vm.dispose();
  });

  test('a channel favorited under the favorites filter gets its programs', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
    ]);
    final vm = LiveTvGuideViewModel(client);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    expect(vm.hasProgramsFor('c110'), isFalse);

    userDataSync.publish('c110', {'IsFavorite': true});
    vm.syncChannelUserData();
    await Future<void>.delayed(Duration.zero);
    expect(vm.hasProgramsFor('c110'), isTrue);
    vm.dispose();
  });

  test('overlapping program requests fetch a channel once', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
    ]);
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
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
    ]);
    final vm = LiveTvGuideViewModel(client);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    when(() => _guide(liveTv)).thenThrow(Exception('offline'));

    userDataSync.publish('c110', {'IsFavorite': true});
    vm.syncChannelUserData();
    await pumpEventQueue();
    expect(vm.hasProgramsFor('c110'), isFalse);

    when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': <dynamic>[]});
    await vm.ensureProgramsForChannels(['c110']);
    expect(vm.hasProgramsFor('c110'), isTrue);
    vm.dispose();
  });

  test('a lazy batch waits on a request already out and retries it', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
    ]);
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

  test('a lineup from before a user switch is dropped', () async {
    final reply = Completer<Map<String, dynamic>>();
    when(
      () => liveTv.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
        addCurrentProgram: any(named: 'addCurrentProgram'),
      ),
    ).thenAnswer((_) => reply.future);
    final vm = LiveTvGuideViewModel(client);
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

    expect(userDataSync.favoriteFor('c1'), isNull);
    vm.dispose();
  });

  group('category filters', () {
    test('Premiere Search uses the unfiltered listings batch size', () async {
      final channels = _numberedChannels(250);
      for (final row in channels.skip(50)) {
        row['Name'] = 'Target ${row['Id']}';
      }
      _stubChannels(liveTv, channels);
      final requests = stubListings((ids, _) => {
        'Items': [for (final id in ids) _program('p-$id', id, isPremiere: true)],
      });
      final vm = await loadGuide(filter: (GuideFilter.premiere, null), sortBy: ChannelSortBy.number);
      expect(requests.single, hasLength(50));
      requests.clear();

      await searchFor(vm, 'Target');

      expect(requests.map((ids) => ids.length), [50, 50, 50, 50]);
      expect(vm.filteredChannels, hasLength(200));
    });

    test('a category chip walks the lineup in flagged batches', () async {
      final channels = List.generate(120, (i) => _channel('c$i', number: '$i'));
      _stubChannels(liveTv, channels);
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

    test('scrolling a category pulls the next batch of channels', () async {
      _stubChannels(
        liveTv,
        List.generate(500, (i) => _channel('c$i', number: '$i')),
      );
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
        _stubChannels(
          liveTv,
          List.generate(500, (i) => _channel('c$i', number: '$i')),
        );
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
      _stubChannels(
        liveTv,
        List.generate(1000, (i) => _channel('c$i', number: '$i')),
      );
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
      _stubChannels(
        liveTv,
        List.generate(120, (i) => _channel('c$i', number: '$i')),
      );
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

    for (final olderIsPage in [false, true]) {
      test(
        'an older category reply cannot overwrite a search (page: $olderIsPage)',
        () async {
          _stubChannels(liveTv, _numberedChannels(400));
          final older = Completer<Map<String, dynamic>>();
          var attempt = 0;
          final requests = stubListings((ids, _) {
            if (++attempt == 1) return _listings(ids.take(24), sports: true);
            if (attempt == 2) return older.future;
            return {'Items': [_program('new', 'c350', isSports: true)]};
          }, category: GuideFilter.sports);
          final vm = await loadGuide();
          await selectFilter(vm, GuideFilter.sports);

          final page = olderIsPage ? vm.loadMorePrograms() : null;
          if (!olderIsPage) vm.setChannelQuery('c350');
          await pumpEventQueue();
          expect(requests[1], contains('c350'));

          await searchFor(vm, 'Ch c350');
          expect(requests.last, ['c350']);
          expectStation(vm, 'c350', programId: 'new');

          older.complete({'Items': [_program('old', 'c350', isSports: true)]});
          await page;
          await pumpEventQueue();
          expect(vm.programsForChannel('c350').single.id, 'new');
        },
      );
    }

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

    test('cleared category Search cannot skip a later page in a new window', () async {
      _stubChannels(liveTv, _numberedChannels(201));
      stubListings((ids, start) {
        final matches = ids.where((id) => id != 'c200' || start == nextWindow);
        return _listings(matches, sports: true, start: start);
      }, category: GuideFilter.sports);
      final vm = await loadGuide(filter: sportsFilter, windowStart: firstWindow);
      expect(vm.hasMorePrograms, isTrue);
      await searchFor(vm, 'Ch c200');
      expect(vm.filteredChannels, isEmpty);
      await searchFor(vm, '');
      await vm.setWindowStart(nextWindow);
      await vm.loadMorePrograms();
      expect(vm.filteredChannels.last.id, 'c200');
      expect(vm.programsForChannel('c200').single.startDate.toUtc(), nextWindow);
    });

    for (final searchBeforeMove in [true, false]) {
      test('category search reads listings in the new window '
          '(search already active: $searchBeforeMove)', () async {
        _stubChannels(liveTv, [_channel('c1'), _channel('c2')]);
        stubListings(
          (ids, start) => _listings(ids, start: start, sports: true),
          category: GuideFilter.sports,
        );
        final vm = await loadGuide(filter: sportsFilter, windowStart: firstWindow);
        expect(vm.programsForChannel('c1').single.startDate.toUtc(), firstWindow);

        if (searchBeforeMove) vm.setChannelQuery('Ch c1');
        await vm.setWindowStart(nextWindow);
        if (!searchBeforeMove) vm.setChannelQuery('Ch c1');
        await pumpEventQueue();

        expectGuide(vm, sportsFilter, ids: ['c1']);
        expect(vm.programsForChannel('c1').single.startDate.toUtc(), nextWindow);
      });
    }

    test('shifting the window re-fetches the active category', () async {
      _stubChannels(liveTv, List.generate(10, (i) => _channel('c$i')));
      when(() => _guide(liveTv, category: GuideFilter.kids)).thenAnswer(
        (_) async => {
          'Items': [_program('k1', 'c5', isKids: true)],
        },
      );

      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      vm.setFilter(GuideFilter.kids);
      await Future<void>.delayed(Duration.zero);
      await vm.shiftWindow(const Duration(hours: 3));

      verify(() => _guide(liveTv, category: GuideFilter.kids)).called(2);
      expect(vm.filteredChannels.map((c) => c.id), ['c5']);
    });
  });

  group('recording changes refresh the loaded rows in place', () {
    Map<String, dynamic> recorded(Map<String, dynamic> program) => {
      ...program,
      'TimerId': 'timer-1',
    };

    for (final fails in [false, true]) {
      test('an old category recording refresh leaves the new window alone (fails: $fails)', () async {
        _stubChannels(liveTv, [_channel('c0')]);
        final pending = Completer<Map<String, dynamic>>();
        var requests = 0;
        stubListings((_, window) {
          if (++requests == 2) return pending.future;
          final listing = _program('sports', 'c0', start: window, isSports: true);
          return {'Items': [window == nextWindow ? recorded(listing) : listing]};
        }, category: GuideFilter.sports);
        final vm = await loadGuide(filter: sportsFilter, windowStart: firstWindow);

        final refresh = vm.recordingChanged();
        await pumpEventQueue();
        await vm.setWindowStart(nextWindow);
        if (fails) {
          pending.completeError(TimeoutException('old recording window'));
        } else {
          pending.complete({'Items': []});
        }
        await refresh;

        expect(requests, 2);
        expectGuide(vm, sportsFilter, ids: ['c0']);
        expect(vm.windowStart, nextWindow);
        await vm.reloadIfRecordingsChanged();
        expect(requests, 3);
        expect(vm.programsForChannel('c0').single.startDate.toUtc(), nextWindow);
        expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
      });
    }

    test('recordingChanged re-reads programs without a loading state', () async {
      _stubChannels(liveTv, [_channel('c0')]);
      when(() => _guide(liveTv)).thenAnswer(
        (_) async => {
          'Items': [_program('p0', 'c0')],
        },
      );
      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      expect(vm.programsForChannel('c0').single.hasTimer, isFalse);

      when(() => _guide(liveTv)).thenAnswer(
        (_) async => {
          'Items': [recorded(_program('p0', 'c0'))],
        },
      );
      final states = <GuideState>[];
      vm.addListener(() => states.add(vm.state));
      final revision = liveTvRecordingRevision.value;
      await vm.recordingChanged();

      expect(states, isNot(contains(GuideState.loading)));
      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c0').single.hasTimer, isTrue);
      expect(liveTvRecordingRevision.value, revision + 1);
    });

    test('a category filter refreshes its own rows too', () async {
      _stubChannels(liveTv, List.generate(10, (i) => _channel('c$i')));
      when(() => _guide(liveTv, category: GuideFilter.kids)).thenAnswer(
        (_) async => {
          'Items': [_program('k1', 'c5', isKids: true)],
        },
      );
      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      vm.setFilter(GuideFilter.kids);
      await Future<void>.delayed(Duration.zero);
      expect(vm.programsForChannel('c5').single.hasTimer, isFalse);

      when(() => _guide(liveTv, category: GuideFilter.kids)).thenAnswer(
        (_) async => {
          'Items': [recorded(_program('k1', 'c5', isKids: true))],
        },
      );
      final states = <GuideState>[];
      vm.addListener(() => states.add(vm.state));
      await vm.recordingChanged();

      expect(states, isNot(contains(GuideState.loading)));
      expect(vm.filteredChannels.map((c) => c.id), ['c5']);
      expect(vm.programsForChannel('c5').single.hasTimer, isTrue);
    });

    test('reloadIfRecordingsChanged does nothing until a recording changes', () async {
      _stubChannels(liveTv, [_channel('c0')]);
      when(() => _guide(liveTv)).thenAnswer(
        (_) async => {
          'Items': [_program('p0', 'c0')],
        },
      );
      final vm = LiveTvGuideViewModel(client);
      await vm.load();
      clearInteractions(liveTv);

      await vm.reloadIfRecordingsChanged();
      verifyNever(() => _guide(liveTv));

      when(() => _guide(liveTv)).thenAnswer(
        (_) async => {
          'Items': [recorded(_program('p0', 'c0'))],
        },
      );
      final states = <GuideState>[];
      vm.addListener(() => states.add(vm.state));
      notifyLiveTvRecordingsChanged();
      await vm.reloadIfRecordingsChanged();

      expect(states, isNot(contains(GuideState.loading)));
      expect(vm.programsForChannel('c0').single.hasTimer, isTrue);

      clearInteractions(liveTv);
      await vm.reloadIfRecordingsChanged();
      verifyNever(() => _guide(liveTv));
    });

    test(
      're-entry after a recording change refreshes the rows in place',
      () async {
        _stubChannels(liveTv, [_channel('c0')]);
        when(() => _guide(liveTv)).thenAnswer(
          (_) async => {
            'Items': [_program('p0', 'c0')],
          },
        );
        final clock = DateTime(2026, 9, 9, 20);
        final vm = LiveTvGuideViewModel(client, now: () => clock);
        await vm.load();
        clearInteractions(liveTv);

        when(() => _guide(liveTv)).thenAnswer(
          (_) async => {
            'Items': [recorded(_program('p0', 'c0'))],
          },
        );
        final states = <GuideState>[];
        vm.addListener(() => states.add(vm.state));
        notifyLiveTvRecordingsChanged();
        await vm.reloadIfStale();

        // A full reload would tear the grid down and lose the row the viewer
        // is coming back to.
        expect(states, isNot(contains(GuideState.loading)));
        expect(vm.programsForChannel('c0').single.hasTimer, isTrue);

        clearInteractions(liveTv);
        await vm.reloadIfStale();
        verifyNever(() => _guide(liveTv));
      },
    );
  });

  test(
    'artworkSourceFor evicts only the oldest entry past the cache cap',
    () async {
      when(
        () => liveTv.getProgram(any(), userId: any(named: 'userId')),
      ).thenAnswer(
        (inv) async => _program(inv.positionalArguments[0] as String, 'c0'),
      );

      final vm = LiveTvGuideViewModel(client);
      GuideProgram program(String id) => GuideProgram(
        id: id,
        channelId: 'c0',
        name: id,
        startDate: DateTime.parse('2026-09-11T10:00:00Z'),
        endDate: DateTime.parse('2026-09-11T10:30:00Z'),
        rawData: const {},
      );

      // One past the cap: a clear-everything eviction would leave only the
      // last entry cached, where the single-entry eviction this guards
      // leaves every entry but the oldest.
      final cap = LiveTvGuideViewModel.artworkCacheCap;
      for (var i = 0; i <= cap; i++) {
        await vm.artworkSourceFor(program('p$i'));
      }

      expect(vm.hasArtworkResult('p0'), isFalse);
      expect(vm.hasArtworkResult('p1'), isTrue);
      expect(vm.hasArtworkResult('p$cap'), isTrue);
    },
  );

  test(
    'a failed artwork lookup does not poison the cache and a later call retries',
    () async {
      var callCount = 0;
      when(
        () => liveTv.getProgram(any(), userId: any(named: 'userId')),
      ).thenAnswer((inv) async {
        callCount++;
        if (callCount == 1) throw Exception('transient failure');
        return _program(inv.positionalArguments[0] as String, 'c0');
      });

      final vm = LiveTvGuideViewModel(client);
      final program = GuideProgram(
        id: 'p1',
        channelId: 'c0',
        name: 'p1',
        startDate: DateTime.parse('2026-09-11T10:00:00Z'),
        endDate: DateTime.parse('2026-09-11T10:30:00Z'),
        rawData: const {},
      );

      final first = await vm.artworkSourceFor(program);
      expect(first, isNull);
      expect(
        vm.hasArtworkResult('p1'),
        isFalse,
        reason:
            'a transient lookup failure must not be cached as a permanent '
            'negative',
      );

      await vm.artworkSourceFor(program);
      expect(
        callCount,
        2,
        reason: 'the retry must issue a fresh request, not reuse a cached '
            'null from the failed attempt',
      );
      expect(
        vm.hasArtworkResult('p1'),
        isTrue,
        reason: 'a genuine (non-error) result is still cached',
      );
    },
  );

  test(
    'same-named programs without an episode title do not share artwork '
    'across channels',
    () async {
      var callCount = 0;
      when(
        () => liveTv.getProgram(any(), userId: any(named: 'userId')),
      ).thenAnswer((inv) async {
        callCount++;
        final id = inv.positionalArguments[0] as String;
        return {
          'Id': id,
          'ChannelId': id == 'p1' ? 'c0' : 'c1',
          'Name': 'Paid Programming',
          'StartDate': '2026-09-11T10:00:00Z',
          'EndDate': '2026-09-11T10:30:00Z',
          'ImageTags': {'Primary': 'tag-$id'},
        };
      });

      final vm = LiveTvGuideViewModel(client);
      GuideProgram filler(String id, String channelId) => GuideProgram(
        id: id,
        channelId: channelId,
        name: 'Paid Programming',
        startDate: DateTime.parse('2026-09-11T10:00:00Z'),
        endDate: DateTime.parse('2026-09-11T10:30:00Z'),
        rawData: const {},
      );

      final first = await vm.artworkSourceFor(filler('p1', 'c0'));
      final second = await vm.artworkSourceFor(filler('p2', 'c1'));

      expect(first?.tag, 'tag-p1');
      expect(
        second?.tag,
        'tag-p2',
        reason: 'a generic name with no episode title recurs across unrelated '
            'channels, so it must not inherit artwork from another channel',
      );
      expect(
        callCount,
        2,
        reason: 'the second channel must resolve its own artwork rather than '
            'reusing the content-key entry of the first',
      );
    },
  );

  test(
    'an empty replacing submission clears the pending prefetch queue',
    () async {
      final completers = <String, Completer<Map<String, dynamic>>>{};
      when(
        () => liveTv.getProgram(any(), userId: any(named: 'userId')),
      ).thenAnswer((inv) {
        final id = inv.positionalArguments[0] as String;
        return completers
            .putIfAbsent(id, () => Completer<Map<String, dynamic>>())
            .future;
      });

      final vm = LiveTvGuideViewModel(client);
      GuideProgram program(String id) => GuideProgram(
        id: id,
        channelId: 'c0',
        name: id,
        startDate: DateTime.parse('2026-09-11T10:00:00Z'),
        endDate: DateTime.parse('2026-09-11T10:30:00Z'),
        rawData: const {},
      );

      // Concurrency is 3, so p0-p2 start and p3/p4 sit queued behind them.
      vm.queueArtworkPrefetch([
        program('p0'),
        program('p1'),
        program('p2'),
        program('p3'),
        program('p4'),
      ]);

      // The guide screen relies on this to drop work for a lineup that a
      // filter has emptied.
      vm.queueArtworkPrefetch(const [], replace: true);

      completers['p0']!.complete(_program('p0', 'c0'));
      await Future<void>.delayed(Duration.zero);
      completers['p1']!.complete(_program('p1', 'c0'));
      await Future<void>.delayed(Duration.zero);
      completers['p2']!.complete(_program('p2', 'c0'));
      await Future<void>.delayed(Duration.zero);

      expect(
        completers.containsKey('p3'),
        isFalse,
        reason: 'an emptied lineup must not keep fetching its old programs',
      );
      expect(completers.containsKey('p4'), isFalse);
    },
  );

  test(
    'replacing the prefetch queue drops previously queued, now-obsolete '
    'programs',
    () async {
      final completers = <String, Completer<Map<String, dynamic>>>{};
      when(
        () => liveTv.getProgram(any(), userId: any(named: 'userId')),
      ).thenAnswer((inv) {
        final id = inv.positionalArguments[0] as String;
        return completers
            .putIfAbsent(id, () => Completer<Map<String, dynamic>>())
            .future;
      });

      final vm = LiveTvGuideViewModel(client);
      GuideProgram program(String id) => GuideProgram(
        id: id,
        channelId: 'c0',
        name: id,
        startDate: DateTime.parse('2026-09-11T10:00:00Z'),
        endDate: DateTime.parse('2026-09-11T10:30:00Z'),
        rawData: const {},
      );

      // Concurrency is 3: p0-p2 start fetching immediately (blocked on
      // their completers) and p3/p4 sit queued behind them, never dequeued.
      vm.queueArtworkPrefetch([
        program('p0'),
        program('p1'),
        program('p2'),
        program('p3'),
        program('p4'),
      ]);

      // Replace the queue with an unrelated program before any of the
      // active three complete.
      vm.queueArtworkPrefetch([program('q0')], replace: true);

      completers['p0']!.complete(_program('p0', 'c0'));
      await Future<void>.delayed(Duration.zero);
      completers['p1']!.complete(_program('p1', 'c0'));
      await Future<void>.delayed(Duration.zero);
      completers['p2']!.complete(_program('p2', 'c0'));
      await Future<void>.delayed(Duration.zero);

      expect(
        completers.containsKey('p3'),
        isFalse,
        reason: 'p3 was only queued, not in flight, and the replace should '
            'have dropped it',
      );
      expect(
        completers.containsKey('p4'),
        isFalse,
        reason: 'p4 was only queued, not in flight, and the replace should '
            'have dropped it',
      );
      expect(
        completers.containsKey('q0'),
        isTrue,
        reason: 'the replacement program should start once a concurrency '
            'slot frees up',
      );
    },
  );

  group("artwork prefetch doesn't run away", () {
    List<GuideProgram> makePrograms(int n) => [
      for (var i = 0; i < n; i++)
        GuideProgram(
          id: 'p$i',
          // Distinct channels, so the content-key cache can't absorb these
          // and hide the behaviour under test.
          channelId: 'c$i',
          name: 'Show $i',
          startDate: DateTime.now().add(const Duration(minutes: 5)),
          endDate: DateTime.now().add(const Duration(minutes: 35)),
          rawData: const {},
        ),
    ];

    test('resubmitting a resolved lineup fetches nothing', () async {
      var fetches = 0;
      when(
        () => liveTv.getProgram(any(), userId: any(named: 'userId')),
      ).thenAnswer((inv) async {
        fetches++;
        final id = inv.positionalArguments[0] as String;
        return _program(id, 'c${id.substring(1)}');
      });

      final vm = LiveTvGuideViewModel(client);
      final programs = makePrograms(600);

      vm.queueArtworkPrefetch(programs, replace: true);
      await pumpEventQueue(times: 5000);
      final settled = fetches;
      expect(settled, programs.length);

      // The screen resubmits the current window on every notification, and
      // every resolved fetch notifies. A submission bigger than the cache
      // used to evict entries that the next pass then re-fetched, so this
      // fed itself instead of settling.
      for (var i = 0; i < 3; i++) {
        vm.queueArtworkPrefetch(programs, replace: true);
        await pumpEventQueue(times: 200);
      }

      expect(fetches, settled);
    });

    test("a server that can't answer getProgram is asked a bounded number "
        'of times', () async {
      var fetches = 0;
      when(
        () => liveTv.getProgram(any(), userId: any(named: 'userId')),
      ).thenAnswer((_) async {
        fetches++;
        throw StateError('no such route');
      });

      final vm = LiveTvGuideViewModel(client);
      final programs = makePrograms(600);

      vm.queueArtworkPrefetch(programs, replace: true);
      await pumpEventQueue(times: 5000);
      // A later resubmission must not restart the storm.
      vm.queueArtworkPrefetch(programs, replace: true);
      await pumpEventQueue(times: 5000);

      expect(vm.artworkLookupsDisabled, isTrue);
      expect(
        fetches,
        lessThan(20),
        reason: "failures aren't cached per program, so without the breaker "
            'every program in the lineup was retried on every resubmission',
      );
    });

    test('a program that already carries its art is never fetched', () async {
      var fetches = 0;
      when(
        () => liveTv.getProgram(any(), userId: any(named: 'userId')),
      ).thenAnswer((inv) async {
        fetches++;
        return _program(inv.positionalArguments[0] as String, 'c0');
      });

      final vm = LiveTvGuideViewModel(client);
      final carriesOwnArt = GuideProgram(
        id: 'p1',
        channelId: 'c1',
        name: 'Show',
        startDate: DateTime.now(),
        endDate: DateTime.now(),
        rawData: const {
          'ImageTags': {'Primary': 'tag1'},
        },
      );

      final source = await vm.artworkSourceFor(carriesOwnArt);

      expect(source?.itemId, 'p1');
      expect(fetches, 0, reason: 'its art came with the program already');
    });
  });

  group('episodeLine', () {
    GuideProgram program({String? episodeTitle, int? season, int? episode}) =>
        GuideProgram(
          id: 'p1',
          channelId: 'c1',
          name: 'Show',
          startDate: DateTime.now(),
          endDate: DateTime.now(),
          episodeTitle: episodeTitle,
          rawData: <String, dynamic>{
            'ParentIndexNumber': ?season,
            'IndexNumber': ?episode,
          },
        );

    test('carries the title and the numbering together', () {
      final line = program(
        episodeTitle: 'The Reckoning',
        season: 1,
        episode: 5,
      ).episodeLine;

      expect(line, 'The Reckoning (S1:E5)');
    });

    // Listings often name an episode without numbering it.
    test('keeps the title when there is no numbering', () {
      expect(
        program(episodeTitle: 'The Reckoning').episodeLine,
        'The Reckoning',
      );
    });

    test('keeps the numbering when there is no title', () {
      expect(program(season: 2, episode: 9).episodeLine, '(S2:E9)');
    });

    test('is empty when the program carries neither', () {
      expect(program().episodeLine, isEmpty);
      expect(program(episodeTitle: '   ').episodeLine, isEmpty);
    });

    test('never renders a null into the line', () {
      for (final line in [
        program(episodeTitle: 'Name').episodeLine,
        program(season: 3, episode: 1).episodeLine,
        program().episodeLine,
      ]) {
        expect(line, isNot(contains('null')));
      }
    });
  });

  group('artwork source picks the right image endpoint', () {
    GuideProgram withRaw(Map<String, dynamic> raw) => GuideProgram(
      id: 'p1',
      channelId: 'c1',
      name: 'Show',
      startDate: DateTime.now(),
      endDate: DateTime.now(),
      rawData: raw,
    );

    test('a parent thumb is flagged so callers use the Thumb endpoint', () {
      final source = withRaw(const {
        'ParentThumbItemId': 'parent1',
        'ParentThumbImageTag': 'thumbtag',
      }).artworkSource;

      expect(source?.itemId, 'parent1');
      expect(source?.tag, 'thumbtag');
      expect(
        source?.isThumb,
        isTrue,
        reason: 'ParentThumbImageTag tags the parent Thumb image, so asking '
            'for its Primary with that tag serves the wrong image or nothing',
      );
    });

    test('a series poster stays on the Primary endpoint', () {
      final source = withRaw(const {
        'SeriesId': 's1',
        'SeriesPrimaryImageTag': 'ptag',
      }).artworkSource;

      expect(source?.itemId, 's1');
      expect(source?.isThumb, isFalse);
    });

    test("the program's own art wins over every fallback", () {
      final source = withRaw(const {
        'ImageTags': {'Primary': 'own'},
        'SeriesId': 's1',
        'SeriesPrimaryImageTag': 'ptag',
        'ParentThumbItemId': 'parent1',
        'ParentThumbImageTag': 'thumbtag',
      }).artworkSource;

      expect(source?.tag, 'own');
      expect(source?.isThumb, isFalse);
    });
  });
}
