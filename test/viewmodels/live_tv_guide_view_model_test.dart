import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/models/live_tv_recording_state.dart';
import 'package:moonfin/data/services/user_data_sync.dart';
import 'package:moonfin/data/viewmodels/live_tv_guide_view_model.dart';
import 'package:moonfin/preference/preference_constants.dart';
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

List<Map<String, dynamic>> _numberedChannels(int count, {Set<int> favorites = const {}}) =>
    List.generate(count, (i) {
      final row = _channel('c$i', number: '$i');
      if (favorites.contains(i)) row['UserData'] = {'IsFavorite': true};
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
    when(() => client.userId).thenReturn('user');
    when(() => _guide(liveTv)).thenAnswer((_) async => {'Items': <dynamic>[]});
  });

  const local = (GuideFilter.all, 'Local');
  const sportsFilter = (GuideFilter.sports, null);
  const favoritesFilter = (GuideFilter.favorites, null);

  LiveTvGuideViewModel makeGuide({
    GuideFilterChoice filter = (GuideFilter.all, null),
    ChannelSortBy? sortBy,
    DateTime Function()? now,
  }) {
    final vm = LiveTvGuideViewModel(
      client,
      includeChannelGroups: client.liveTvApi is ChannelGroupApi,
      initialFilter: filter,
      initialSortBy: sortBy,
      now: now,
    );
    addTearDown(vm.dispose);
    return vm;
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

  void stubListings(
    FutureOr<Map<String, dynamic>> Function(List<String> ids, DateTime start) reply, {
    GuideFilter? category,
  }) {
    final api = client.liveTvApi;
    when(() => _guide(api, category: category)).thenAnswer(
      (call) async => reply(_requestedIds(call), call.namedArguments[#startDate] as DateTime),
    );
  }

  Completer<Map<String, dynamic>> holdListings(GuideFilter category) {
    final page = Completer<Map<String, dynamic>>();
    stubListings((_, _) => page.future, category: category);
    return page;
  }

  Completer<Map<String, dynamic>> holdSportsAt(DateTime window) {
    final page = Completer<Map<String, dynamic>>();
    stubListings(
      (ids, start) => start == window ? page.future : _listings(ids, sports: true),
      category: GuideFilter.sports,
    );
    return page;
  }

  Future<LiveTvGuideViewModel> loadGuide({
    GuideFilterChoice filter = (GuideFilter.all, null),
    ChannelSortBy? sortBy,
    DateTime? windowStart,
    String? query,
  }) async {
    final vm = makeGuide(filter: filter, sortBy: sortBy);
    if (query != null) vm.setChannelQuery(query);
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

  test('channel Search folds accents within a group', () async {
    final channels = [
      _channel('c0', number: '1')..['Name'] = 'Caf\u00e9 One',
      _channel('c1', number: '2')..['Name'] = 'Cafe\u0301 Two',
      _channel('c2', number: '3')..['Name'] = 'Cafe Three',
      _channel('c3', number: '4')..['Name'] = 'Caf\u00e9 Four',
    ];
    final api = stubGroups(channels, groups: const {
      'c0': {'Local'},
      'c1': {'Local'},
      'c2': {'Local'},
      'c3': {'Other'},
    });
    when(() => _guide(api)).thenAnswer((_) async => {'Items': []});
    final vm = await loadGuide(filter: local);

    for (final query in [' CAF\u00c9 ', 'CAFE\u0301', 'cafe']) {
      vm.setChannelQuery(query);
      expect(vm.filteredChannels.map((channel) => channel.name), [
        'Caf\u00e9 One',
        'Cafe\u0301 Two',
        'Cafe Three',
      ]);
      expect(vm.surfingChannels.map((channel) => channel.id), ['c0', 'c1', 'c2']);
    }
  });

  test('category Search rechecks a listing when a recording changes during lookup', () async {
    _stubChannels(liveTv, _numberedChannels(201));
    final beforeRecording = Completer<Map<String, dynamic>>();
    var lookups = 0;
    stubListings((ids, _) {
      if (!ids.contains('c200')) return _listings(ids, sports: true);
      if (++lookups == 1) return beforeRecording.future;
      return {'Items': [
        _program('p-c200', 'c200', isSports: true)..['TimerId'] = 'recording',
      ]};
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

  test('group search keeps the surfing lineup and partial replies retain confirmed groups', () async {
    final api = _useGroupedApi(client);
    final channels = [
      for (final id in ['1', '2', '3']) _channel(id, number: '10$id'),
    ];
    final lineup = ChannelGroupLineup(const {
      '1': {'Local'},
      '2': {'Other'},
      '3': {'Local'},
    }, channels: channels);
    final replies = <ChannelGroupLineup?>[
      lineup,
      ChannelGroupLineup(
        const {
          '1': {'Local'},
          'private': {'Hidden'},
        },
        channels: [channels.first, _channel('private')],
        partial: true,
        unresolvedChannelIds: const {'2', '3'},
      ),
      null,
      lineup,
    ].iterator;
    _stubChannels(api, channels);
    when(() => _guide(api)).thenAnswer((_) async => {'Items': []});
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async {
      replies.moveNext();
      return replies.current ?? (throw TimeoutException('Moonbase'));
    });

    final vm = await loadGuide();
    expect(vm.availableGroups, ['Local', 'Other']);
    expect(vm.channelCountForGroup('Local'), 2);
    vm.setFilter(GuideFilter.all, group: 'Local');
    for (final (query, expected) in [
      ('103', ['3']),
      ('102', <String>[]),
    ]) {
      vm.setChannelQuery(query);
      expect(vm.filteredChannels.map((c) => c.id), expected);
      expect(vm.surfingChannels.map((c) => c.id), ['1', '3']);
    }
    vm.setChannelQuery('');
    await vm.load();
    expect(vm.selectedGroup, 'Local');
    expect(vm.availableGroups, ['Local']);
    expect(vm.channelCountForGroup('Local'), 1);
    expect(vm.filteredChannels.single.id, '1');

    vm.setFilter(GuideFilter.all);
    expect(vm.filteredChannels.map((c) => c.id), ['1', '2', '3']);
    expect(vm.groupsForChannel('2'), isEmpty);
    vm.setFilter(GuideFilter.all, group: 'Local');
    await vm.load();
    expect(vm.filterChoice, (GuideFilter.all, null));
    expect(vm.availableGroups, isEmpty);
    expect(vm.filteredChannels.map((c) => c.id), ['1', '2', '3']);
    await vm.load();
    expect(vm.availableGroups, ['Local', 'Other']);
  });

  for (final filter in [GuideFilter.sports, GuideFilter.favorites]) {
    test('opening $filter requests only the selected filter', () async {
      _stubChannels(liveTv, _numberedChannels(60, favorites: {59}));
      final requests = <(bool, List<String>)>[];
      when(() => _guide(liveTv)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        final sports = call.namedArguments[#isSports] == true;
        requests.add((sports, ids));
        return _listings(ids.where((id) => id == 'c59'), sports: sports);
      });
      final vm = await loadGuide(filter: (filter, null));

      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c59');
      expect(vm.programsForChannel('c59').single.id, 'p-c59');
      expect(requests.single.$1, filter == GuideFilter.sports);
      expect(requests.single.$2, filter == GuideFilter.sports
          ? List.generate(60, (i) => 'c$i')
          : ['c59']);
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
      final first = DateTime.utc(2026, 9, 11, 10);
      final next = first.add(const Duration(hours: 1));
      final pending = Completer<void>();
      var held = false;
      stubListings((ids, window) async {
        if (window == next && ids.contains('c59')) {
          held = true;
          await pending.future;
        }
        return _listings(ids, start: window);
      });
      final vm = makeGuide(filter: favoritesFilter);
      if (reloading) await vm.load(windowStart: first);
      await searchFor(vm, 'East');

      final loading = reloading
          ? vm.shiftWindow(const Duration(hours: 1))
          : vm.load(windowStart: next);
      await pumpEventQueue();
      expect(held, isTrue);
      expect(vm.state, GuideState.loading);
      if (favoriting) {
        userDataSync.publish('c60', {'IsFavorite': true});
        vm.syncChannelUserData();
      } else {
        vm.setChannelQuery('');
      }
      pending.complete();
      await loading;

      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c60').map((listing) => listing.startDate.toUtc()), [next]);
    });
  }

  test('opening Sports can switch to All Channels while listings load', () async {
    _stubChannels(liveTv, [_channel('c0')]);
    final sports = holdListings(GuideFilter.sports);
    stubListings((ids, _) => _listings(ids), category: GuideFilter.all);
    final vm = makeGuide(filter: sportsFilter);

    final opening = vm.load();
    await pumpEventQueue();
    verifyNever(() => _guide(liveTv, category: GuideFilter.all));
    vm.setFilter(GuideFilter.all);
    sports.complete({'Items': [_program('sports', 'c0', isSports: true)]});
    await opening;

    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c0').single.id, 'p-c0');
    verify(() => _guide(liveTv, category: GuideFilter.all)).called(1);
  });

  for (final openingFilter in [GuideFilter.sports, GuideFilter.favorites]) {
    test('changing the filter from $openingFilter during opening keeps Kids loading', () async {
      _stubChannels(liveTv, [_channel('c0')..['UserData'] = {'IsFavorite': true}]);
      final firstPage = holdListings(openingFilter == GuideFilter.favorites ? GuideFilter.all : openingFilter);
      final kids = holdListings(GuideFilter.kids);
      final vm = makeGuide(filter: (openingFilter, null));

      final opening = vm.load();
      await pumpEventQueue();
      vm.setFilter(GuideFilter.kids);
      await pumpEventQueue();
      firstPage.complete({'Items': [_program('sports', 'c0', isSports: true)]});
      await opening;
      final stateWhileKidsLoads = vm.state;
      kids.complete({'Items': [_program('kids', 'c0', isKids: true)]});
      await pumpEventQueue();

      expect(stateWhileKidsLoads, GuideState.loading);
      expect(vm.state, GuideState.ready);
      expect(vm.filter, GuideFilter.kids);
      expect(vm.programsForChannel('c0').single.id, 'kids');
    });
  }

  for (final viaAllChannels in [false, true]) {
    test('Favorites loads its own listings during opening (via All Channels: $viaAllChannels)', () async {
      _stubChannels(liveTv, _numberedChannels(60, favorites: {59}));
      final sports = holdListings(GuideFilter.sports);
      final requests = <List<String>>[];
      final allChannels = Completer<void>();
      stubListings((ids, _) async {
        requests.add(ids);
        if (ids.length > 1) await allChannels.future;
        return _listings(ids);
      }, category: GuideFilter.all);
      final vm = makeGuide(filter: sportsFilter);

      final opening = vm.load();
      await pumpEventQueue();
      if (viaAllChannels) {
        vm.setFilter(GuideFilter.all);
        sports.complete({'Items': []});
        await pumpEventQueue();
        expect(requests.single, hasLength(50));
      }
      vm.setFilter(GuideFilter.favorites);
      if (viaAllChannels) {
        allChannels.complete();
      } else {
        sports.complete({'Items': []});
      }
      await opening;

      expect(vm.state, GuideState.ready);
      expect(vm.filter, GuideFilter.favorites);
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
    final vm = makeGuide(filter: sportsFilter);

    final opening = vm.load();
    await pumpEventQueue();
    vm.setChannelQuery('Ch c200');
    browse.completeError(TimeoutException('browse'));
    await pumpEventQueue();
    vm.setChannelQuery('');
    search.complete({'Items': []});
    await opening;

    expect(vm.state, GuideState.ready);
    expect(pageRequests, 2);
    expect(vm.filteredChannels.single.id, 'c0');
  });

  for (final openingFavorites in [true, false]) {
    test(
      openingFavorites
          ? 'a late Favorites opening failure does not block All Channels'
          : 'a late All Channels opening failure does not block Favorites',
      () async {
        final last = openingFavorites ? 59 : 1;
        _stubChannels(liveTv, _numberedChannels(last + 1, favorites: {last}));
        final pending = Completer<Map<String, dynamic>>();
        final requests = <List<String>>[];
        stubListings((ids, _) {
          requests.add(ids);
          return requests.length == 1 ? pending.future : _listings(ids);
        });
        final vm = makeGuide(filter: openingFavorites ? favoritesFilter : (GuideFilter.all, null));
        final opening = vm.load();
        await pumpEventQueue();
        expect(requests.single, openingFavorites ? ['c59'] : ['c0', 'c1']);

        vm.setFilter(openingFavorites ? GuideFilter.all : GuideFilter.favorites);
        pending.completeError(TimeoutException('obsolete listings'));
        await opening;

        expect(vm.state, GuideState.ready);
        expect(requests, hasLength(2));
        if (!openingFavorites) expect(requests.last, ['c1']);
        final id = openingFavorites ? 'c0' : 'c1';
        expect(vm.programsForChannel(id).single.id, 'p-$id');
      },
    );
  }

  for (final filter in [GuideFilter.all, GuideFilter.favorites]) {
    test('clearing $filter search can be retried after a listings failure', () async {
      _stubChannels(liveTv, _numberedChannels(120, favorites: {118, 119}));
      final requests = <List<String>>[];
      var offline = false;
      stubListings((ids, _) {
        requests.add(ids);
        if (offline) throw TimeoutException('listings');
        return _listings(ids);
      });
      final vm = await loadGuide(filter: (filter, null), query: 'Ch c119');

      final favorites = filter == GuideFilter.favorites;
      final missing = favorites ? 'c118' : 'c0';
      expect(requests, [['c119']]);
      expect(vm.hasProgramsFor(missing), isFalse);
      offline = true;
      await searchFor(vm, '');
      expect(requests.last, favorites ? ['c118'] : contains('c0'));
      expect(vm.state, GuideState.error);

      offline = false;
      await vm.retry();
      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel(missing).single.id, 'p-$missing');
      if (favorites) expect(requests.last, ['c118', 'c119']);
    });
  }

  for (final retryFails in [false, true]) {
    test('clearing Favorites Search recovers a failed shared request (retry fails: $retryFails)', () async {
      _stubChannels(liveTv, _numberedChannels(120, favorites: {118, 119}));
      final search = Completer<Map<String, dynamic>>();
      var requests = 0;
      stubListings((ids, _) {
        if (ids.contains('c119')) {
          if (++requests == 1) return search.future;
          if (retryFails && requests == 2) {
            throw TimeoutException('favorite listings');
          }
        }
        return _listings(ids);
      });
      final vm = await loadGuide(filter: favoritesFilter, query: 'Ch c118');
      await searchFor(vm, 'Ch c119');
      vm.setChannelQuery('');
      search.completeError(TimeoutException('obsolete search'));
      await pumpEventQueue();

      expect(requests, 2);
      expect(vm.hasProgramsFor('c119'), !retryFails);
      expect(vm.state, retryFails ? GuideState.error : GuideState.ready);
      if (retryFails) {
        await vm.retry();
        expect(vm.state, GuideState.ready);
        expect(vm.hasProgramsFor('c119'), isTrue);
      }
    });
  }

  for (final narrowSearch in [false, true]) {
    test('opening Favorites only fetches the current Search (narrow: $narrowSearch)', () async {
      final channels = _numberedChannels(60);
      for (final channel in channels) {
        channel['Name'] = 'East ${channel['Id']}';
        channel['UserData'] = {'IsFavorite': true};
      }
      _stubChannels(liveTv, channels);
      final firstPage = Completer<void>();
      final requests = <List<String>>[];
      stubListings((ids, _) async {
        requests.add(ids);
        if (requests.length == 1) {
          await firstPage.future;
          return _listings(ids);
        }
        throw TimeoutException('second Favorites page');
      });
      final vm = makeGuide(filter: favoritesFilter);
      vm.setChannelQuery('East');
      final opening = vm.load();
      await pumpEventQueue();
      expect(requests.single, hasLength(50));
      if (narrowSearch) vm.setChannelQuery('East c0');
      firstPage.complete();
      await opening;

      expect(requests, hasLength(narrowSearch ? 1 : 2));
      expect(vm.state, narrowSearch ? GuideState.ready : GuideState.error);
      if (narrowSearch) {
        expect(vm.filteredChannels.single.id, 'c0');
        expect(vm.hasProgramsFor('c0'), isTrue);
      }
    });
  }

  for (final change in ['window move', 'sort', 'refresh', 'refresh then leave']) {
    test('Favorites Search restoration follows a $change', () async {
      _stubChannels(liveTv, _numberedChannels(120, favorites: {118, 119}));
      final first = DateTime.utc(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      final stale = Completer<void>();
      var oldRestoreStarted = false;
      stubListings((ids, start) async {
        if (start == first && ids.contains('c118') && !oldRestoreStarted) {
          oldRestoreStarted = true;
          await stale.future;
        }
        return _listings(ids, start: start);
      });
      final vm = await loadGuide(filter: favoritesFilter, sortBy: ChannelSortBy.name, query: 'Ch c119', windowStart: first);
      await searchFor(vm, '');
      expect(oldRestoreStarted, isTrue);

      if (change == 'sort') {
        vm.setSortBy(ChannelSortBy.number);
      } else if (change == 'window move') {
        await vm.setWindowStart(next, livePosition: true);
      } else {
        await vm.replacePrograms(channelIds: ['c119'], from: first, to: next);
        if (change == 'refresh then leave') vm.setFilter(GuideFilter.all);
        stale.completeError(TimeoutException('old Favorites listings'));
      }
      await pumpEventQueue();
      if (change == 'refresh then leave') {
        expect(vm.filter, GuideFilter.all);
        expect(vm.hasProgramsFor('c118'), isFalse);
        expect(vm.state, GuideState.ready);
        return;
      }
      final window = change == 'window move' ? next : first;
      expect(vm.programsForChannel('c118').single.startDate.toUtc(), window);
      expect(vm.programsForChannel('c119').single.startDate.toUtc(), window);
      if (!stale.isCompleted) {
        stale.completeError(TimeoutException('old Favorites listings'));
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
    final requests = <List<String>>[];
    stubListings((ids, _) async {
      requests.add(ids);
      if (ids.contains('c0')) await initial.future;
      if (ids.contains('c59')) await favorites.future;
      return _listings(ids);
    });
    final vm = makeGuide();
    final loading = vm.load();
    await pumpEventQueue();
    vm.setFilter(GuideFilter.favorites);
    initial.complete();
    await pumpEventQueue();
    expect(requests.last, ['c59']);
    vm.setFilter(GuideFilter.all, group: 'Local');
    favorites.complete();
    await loading;

    expect(vm.state, GuideState.ready);
    expect(vm.filterChoice, local);
    expect(requests.last, ['c60']);
    expect(vm.programsForChannel('c60').single.id, 'p-c60');
  });

  for (final offset in [-8, 8]) {
    test('carousel replaces a loaded Guide window outside now (offset: $offset)', () async {
      final now = DateTime.utc(2026, 9, 11, 10);
      _stubChannels(liveTv, [_channel('c0')]);
      final starts = <DateTime>[];
      stubListings((ids, start) {
        starts.add(start.toUtc());
        return _listings(ids, start: start);
      });
      final vm = makeGuide(now: () => now);
      final offLive = now.add(Duration(hours: offset));
      await vm.load(windowStart: offLive);
      await vm.ensureProgramsForChannels(['c0', 'new'], fromPlaybackLineup: true);
      await vm.ensureProgramsForChannels(['c0', 'new'], fromPlaybackLineup: true);

      final liveStart = now.subtract(LiveTvGuideViewModel.rollingRefreshLookback);
      expect(starts, [offLive, liveStart]);
      for (final id in ['c0', 'new']) {
        expect(vm.unfilteredProgramsForChannel(id).single.startDate.toUtc(), liveStart);
      }
    });
  }

  test('cached lineup metadata keeps playback order and uncached stations', () async {
    _stubChannels(liveTv, [
      _channel('a')..['Name'] = 'Cached A',
      _channel('b')..['Name'] = 'Cached B',
    ]);
    final vm = await loadGuide();

    final lineup = vm.channelsWithCachedMetadata(const [
      GuideChannel(id: 'b', name: 'Old B', rawData: {}),
      GuideChannel(id: 'outside', name: 'Uncached', rawData: {}),
      GuideChannel(id: 'a', name: 'Old A', rawData: {}),
    ]);
    expect(lineup.map((channel) => channel.name), [
      'Cached B',
      'Uncached',
      'Cached A',
    ]);
  });

  test('a refresh retires a carousel batch until the next visible load', () async {
    var now = DateTime.utc(2026, 9, 11, 10);
    final first = now;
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
    final vm = makeGuide(now: () => now);
    await vm.load(windowStart: first);
    final visible = vm.ensureProgramsForChannels(['outside'], fromPlaybackLineup: true);
    await pumpEventQueue();
    now = vm.windowEnd.add(const Duration(minutes: 1));
    await vm.refreshCarouselPrograms();
    pending.complete(_listings(['outside']));
    await visible;

    expect(requestedStarts, [first]);
    expect(vm.hasUnfilteredListingsFor('outside'), isFalse);
    await vm.ensureProgramsForChannels(['outside'], fromPlaybackLineup: true);
    final liveStart = now.subtract(LiveTvGuideViewModel.rollingRefreshLookback);
    expect(requestedStarts, [first, liveStart]);
    expect(vm.unfilteredProgramsForChannel('outside').single.startDate.toUtc(), liveStart);
  });

  test('superseded carousel listings are not kept for later refreshes', () async {
    _stubChannels(liveTv, [_channel('c0')]);
    final pending = Completer<Map<String, dynamic>>();
    stubListings((ids, _) {
      return ids.contains('left') ? pending.future : _listings(ids);
    });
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

  test('a superseded targeted open cannot update the current lineup', () async {
    _stubChannels(liveTv, [_channel('c0')]);
    final retired = Completer<Map<String, dynamic>>();
    final requests = <String>[];
    stubListings((ids, _) {
      final id = ids.single;
      requests.add(id);
      return requests.length == 1 ? retired.future : _listings([id]);
    });
    final vm = makeGuide();
    final first = vm.load(initialChannelIds: ['retired']);
    await pumpEventQueue();
    await vm.load(initialChannelIds: ['current']);
    retired.complete(_listings(['retired']));
    await first;

    expect(requests, ['retired', 'current']);
    expect(vm.hasUnfilteredListingsFor('retired'), isFalse);
    expect(vm.hasUnfilteredListingsFor('current'), isTrue);
  });

  for (final (selection, choice) in [
    ('a named group', local),
    ('Favorites Search', (GuideFilter.favorites, null)),
    ('All Channels Search', (GuideFilter.all, null)),
  ]) {
    for (final retryFails in [false, true]) {
      test('shared listings recover in $selection (retry fails: $retryFails)', () async {
        stubGroups(_numberedChannels(51, favorites: {50}), groups: {'c50': {'Local'}});
        final pending = Completer<Map<String, dynamic>>();
        final replacementError = TimeoutException('current listings');
        var requests = 0;
        stubListings((ids, _) {
          if (ids.contains('c50')) {
            if (++requests == 1) return pending.future;
            if (retryFails && requests == 2) throw replacementError;
          }
          return _listings(ids);
        });
        final vm = await loadGuide(sortBy: ChannelSortBy.number);
        vm.setFilter(GuideFilter.favorites);
        vm.setFilter(choice.$1, group: choice.$2);
        if (choice.$2 == null) vm.setChannelQuery('Ch c50');
        await pumpEventQueue();
        expect(requests, 1);

        pending.completeError(TimeoutException('old Favorites listings'));
        await pumpEventQueue();
        expect(vm.filterChoice, choice);
        expect(vm.filteredChannels.single.id, 'c50');
        expect(requests, 2);
        if (retryFails) {
          expect(vm.state, GuideState.error);
          expect(vm.error, same(replacementError));
          await vm.retry();
          expect(requests, 3);
        }
        expect(vm.state, GuideState.ready);
        expect(vm.filterChoice, choice);
        expect(vm.filteredChannels.single.id, 'c50');
        expect(vm.programsForChannel('c50').single.id, 'p-c50');
      });
    }
  }

  test('group Retry refreshes the lineup after a viewer session change', () async {
    final api = stubGroups(_numberedChannels(51));
    when(() => api.getChannelGroups(userId: 'next')).thenAnswer(
      (_) async => ChannelGroupLineup(
        const {'new': {'Local'}},
        channels: [_channel('new')],
      ),
    );
    final requests = <List<String>>[];
    stubListings((ids, _) {
      requests.add(ids);
      if (requests.length == 2) throw TimeoutException('later group page');
      return _listings(ids);
    });
    final vm = await loadGuide(filter: local);
    await vm.loadMorePrograms();
    expect(vm.state, GuideState.error);

    userDataSync.reset();
    when(() => client.userId).thenReturn('next');
    await vm.retry();

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.map((channel) => channel.id), ['new']);
    expect(vm.filterChoice, local);
    expect(requests.skip(1), [['c50'], ['new']]);
  });

  test('Favorites offers Retry for a station unloaded by the previous group', () async {
    stubGroups(_numberedChannels(2, favorites: {1}), groups: {'c0': {'Local'}});
    var favoriteRequests = 0;
    stubListings((ids, _) {
      if (ids.contains('c1') && ++favoriteRequests == 1) {
        throw TimeoutException('favorite listings');
      }
      return _listings(ids);
    });
    final vm = await loadGuide(filter: local);
    expect(favoriteRequests, 0);

    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(vm.state, GuideState.error);
    await vm.retry();
    expect(vm.filterChoice, (GuideFilter.favorites, null));
    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c1').single.id, 'p-c1');
    expect(favoriteRequests, 2);
  });

  for (final choice in [favoritesFilter, local, (GuideFilter.all, null)]) {
    final favorites = choice == favoritesFilter;
    test(
      favorites
          ? 'opening Favorites follows a live window move during the first request'
          : 'the opening group or Search follows a live window move ($choice)',
      () async {
        final channels = [
          _channel('c1')..['Name'] = 'Channel 1',
          _channel('c9')..['Name'] = 'Channel 9',
        ];
        _GroupedLiveTvApi? api;
        if (favorites) {
          channels.first['UserData'] = {'IsFavorite': true};
          _stubChannels(liveTv, channels);
        } else {
          api = stubGroups(channels, groups: {'c1': {'Local'}});
        }
        final first = DateTime.utc(2026, 9, 11, 10);
        final next = first.add(const Duration(minutes: 30));
        final pending = Completer<void>();
        final windows = <DateTime>[];
        stubListings((ids, window) async {
          windows.add(window);
          expect(ids, ['c1']);
          if (window == first) await pending.future;
          return _listings(ids, start: window);
        });
        final vm = makeGuide(filter: choice);
        if (choice == (GuideFilter.all, null)) vm.setChannelQuery('Channel 1');
        final opening = vm.load(windowStart: first);
        await pumpEventQueue();
        expect(vm.state, GuideState.loading);
        await vm.setWindowStart(next, livePosition: true);
        pending.complete();
        await opening;

        expect(vm.filterChoice, choice);
        expect(vm.state, GuideState.ready);
        expect(windows, [first, next]);
        expect(vm.programsForChannel('c1').single.startDate.toUtc(), next);
        if (api case final grouped?) {
          verify(() => grouped.getChannelGroups(userId: 'user')).called(1);
        }
      },
    );
  }

  test('Favorites First does not skip a promoted station in a named group', () async {
    stubGroups(_numberedChannels(120));
    final page = Completer<Map<String, dynamic>>();
    var pageRequested = false;
    stubListings((ids, _) {
      if (!pageRequested && ids.contains('c50')) {
        pageRequested = true;
        return page.future;
      }
      return _listings(ids);
    });
    final vm = await loadGuide(filter: local, sortBy: ChannelSortBy.favoritesFirst);
    final loading = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(pageRequested, isTrue);

    userDataSync.publish('c119', {'IsFavorite': true});
    vm.syncChannelUserData();
    page.complete(_listings([for (var i = 50; i < 100; i++) 'c$i']));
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
          return ChannelGroupLineup(const {
            'c110': {'Local'},
          }, channels: failOnOpen ? channels : null);
        });
        var offline = true;
        stubListings((ids, start) {
          if (offline && ids.contains('c110')) {
            throw TimeoutException('listings');
          }
          return _listings(ids, start: start);
        });
        final vm = await loadGuide(filter: failOnOpen ? local : (GuideFilter.all, null));
        if (!failOnOpen) vm.setFilter(GuideFilter.all, group: 'Local');
        await pumpEventQueue();
        expect(vm.filterChoice, local);
        expect(vm.state, GuideState.error);

        offline = false;
        final next = vm.windowStart.add(Duration(hours: failOnOpen ? 1 : 0));
        await vm.retry(windowStart: next);
        expect(vm.state, GuideState.ready);
        expect(vm.filterChoice, local);
        expect(vm.filteredChannels.single.id, 'c110');
        final listing = vm.programsForChannel('c110').single;
        expect(listing.id, 'p-c110');
        expect(listing.startDate.isAtSameMomentAs(next), isTrue);
        expect(discoveries, 1);
      },
    );
  }

  for (final editQuery in [false, true]) {
    test('sorting during the opening category search keeps the current match (edit: $editQuery)', () async {
      _stubChannels(liveTv, _numberedChannels(400));
      final pending = Completer<void>();
      final targetedRequests = <String>[];
      stubListings((ids, _) async {
        if (ids.singleOrNull case final id?) {
          targetedRequests.add(id);
          if (id == 'c350') await pending.future;
        }
        return _listings(ids.take(30), sports: true);
      }, category: GuideFilter.sports);
      final vm = makeGuide(filter: sportsFilter);
      vm.setChannelQuery('Ch c350');
      final opening = vm.load();
      await pumpEventQueue();
      expect(vm.state, GuideState.loading);
      expect(targetedRequests, ['c350']);

      if (editQuery) vm.setChannelQuery('Ch c390');
      vm.setSortBy(ChannelSortBy.name);
      pending.complete();
      await opening;

      expect(vm.state, GuideState.ready);
      expect(vm.sortBy, ChannelSortBy.name);
      expect(vm.filteredChannels.map((channel) => channel.id), [editQuery ? 'c390' : 'c350']);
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
        _stubChannels(liveTv, _numberedChannels(400));
        final heldSearch = Completer<Map<String, dynamic>>();
        final requests = <List<String>>[];
        var holding = false;
        stubListings((ids, _) {
          requests.add(ids);
          if (!holding && ids.length == 1 && ids.single == 'c350') {
            holding = true;
            return heldSearch.future;
          }
          return _listings(ids.take(30), sports: true);
        }, category: GuideFilter.sports);
        final vm = await loadGuide();
        vm.setFilter(GuideFilter.sports);
        if (!activating) await pumpEventQueue();
        await searchFor(vm, 'Ch c350');
        expect(holding, isTrue);
        if (activating) expect(vm.state, GuideState.loading);
        if (clearSearch) vm.setChannelQuery('');
        vm.setSortBy(ChannelSortBy.name);
        await pumpEventQueue();
        heldSearch.complete({'Items': []});
        await pumpEventQueue();

        expect(vm.state, GuideState.ready);
        if (clearSearch) {
          expect(vm.filteredChannels.length, greaterThan(1));
        } else {
          expect(vm.filteredChannels.single.id, 'c350');
          expect(vm.programsForChannel('c350').single.id, 'p-c350');
        }
        if (!activating) {
          expect(requests.skip(1), [
            ['c350'],
            ['c350'],
          ]);
        }
      },
    );
  }

  for (final filter in [GuideFilter.all, GuideFilter.favorites]) {
    test('leaving a stale Sports search loads ${filter.name}', () async {
      final favorites = filter == GuideFilter.favorites;
      final index = favorites ? 59 : 0;
      final target = 'c$index';
      _stubChannels(liveTv, _numberedChannels(index + 1, favorites: {index}));
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      stubListings((ids, start) => {
        'Items': [
          if (start == next && ids.contains(target)) _program('new-listing', target, start: next),
        ],
      });
      final oldPage = holdSportsAt(next);
      final vm = await loadGuide(filter: sportsFilter, windowStart: first);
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
    var allChannelsRequested = false;
    stubListings((ids, _) {
      if (ids.contains('c1')) {
        allChannelsRequested = true;
        return allChannels.future;
      }
      return {'Items': <dynamic>[]};
    });
    stubListings((ids, _) => _listings(ids, sports: true), category: GuideFilter.sports);
    final vm = await loadGuide(filter: local);
    expect(vm.filteredChannels.single.id, 'c0');

    vm.setFilter(GuideFilter.all);
    await pumpEventQueue();
    vm.setFilter(GuideFilter.sports);
    await pumpEventQueue();
    expect(vm.state, GuideState.ready);

    expect(allChannelsRequested, isTrue);
    allChannels.completeError(Exception('All Channels offline'));
    await pumpEventQueue();

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.map((c) => c.id), ['c0', 'c1']);
  });

  test('removing a searched favorite restarts a pending listing page', () async {
    final channels = _numberedChannels(120);
    for (final channel in channels) {
      channel['UserData'] = {'IsFavorite': true};
    }
    _stubChannels(liveTv, channels);
    stubUnfavorite('c0');
    final pendingPage = Completer<Map<String, dynamic>>();
    stubListings((ids, _) {
      if (ids.contains('c51')) return pendingPage.future;
      return {'Items': <dynamic>[]};
    });
    final vm = await loadGuide();
    await searchFor(vm, 'Ch');
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    final loading = vm.loadMorePrograms();
    await pumpEventQueue();
    expect(vm.hasProgramsFor('c51'), isFalse);

    await vm.toggleChannelFavorite('c0');
    pendingPage.complete({'Items': <dynamic>[]});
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
      stubListings((ids, _) {
        if (ids.contains('c50')) throw failure;
        return {'Items': []};
      });
      final vm = await loadGuide();
      vm.setFilter(GuideFilter.favorites);
      vm.setChannelQuery('Ch c50');
      userDataSync.publish('c50', {'IsFavorite': true});
      vm.syncChannelUserData();
      await pumpEventQueue();
      expect(vm.error, same(failure));

      if (sync) {
        userDataSync.publish('c50', {'IsFavorite': false});
        vm.syncChannelUserData();
      } else {
        await vm.toggleChannelFavorite('c50');
      }

      expect(vm.filteredChannels, isEmpty);
      expect(vm.state, GuideState.ready);
      expect(vm.error, isNull);
    });
  }

  test('reopening Sports restarts its canceled opening page', () async {
    _stubChannels(liveTv, [_channel('c1')]);
    final firstPage = Completer<Map<String, dynamic>>();
    var requests = 0;
    stubListings(
      (ids, _) => ++requests == 1 ? firstPage.future : _listings(ids, sports: true),
      category: GuideFilter.sports,
    );
    final vm = makeGuide(filter: sportsFilter);
    final opening = vm.load();
    await pumpEventQueue();
    expect(requests, 1);

    vm.setFilter(GuideFilter.all);
    firstPage.complete({'Items': <dynamic>[]});
    await opening;
    expect(vm.state, GuideState.ready);
    vm.setFilter(GuideFilter.sports);
    await pumpEventQueue();

    expect(vm.state, GuideState.ready);
    expect(requests, 2);
    expect(vm.filteredChannels.single.id, 'c1');
  });

  test('sorting during a searched date reload keeps the result', () async {
    final start = DateTime(2026, 9, 11, 10);
    final next = start.add(const Duration(days: 1));
    _stubChannels(liveTv, _numberedChannels(400));
    final oldSearch = Completer<Map<String, dynamic>>();
    final newSearch = Completer<Map<String, dynamic>>();
    var searchRequests = 0;
    stubListings((ids, date) {
      if (date == next && ids.singleOrNull == 'c350') {
        return ++searchRequests == 1 ? oldSearch.future : newSearch.future;
      }
      return _listings(ids.take(25), start: date, sports: true);
    }, category: GuideFilter.sports);
    final vm = await loadGuide(filter: sportsFilter, sortBy: ChannelSortBy.number, windowStart: start);
    await searchFor(vm, 'Ch c350');
    expect(vm.filteredChannels.single.id, 'c350');

    final loading = vm.setDate(next);
    await pumpEventQueue();
    expect(searchRequests, 1);
    vm.setSortBy(ChannelSortBy.name);
    oldSearch.complete({'Items': []});
    await loading;
    await pumpEventQueue();
    expect(vm.state, GuideState.loading);
    expect(searchRequests, 2);
    newSearch.complete(_listings(['c350'], start: next, sports: true));
    await pumpEventQueue();

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.single.id, 'c350');
    expect(vm.programsForChannel('c350').single.startDate, next);
  });

  test('the new category owns loading during a date reload', () async {
    _stubChannels(liveTv, [_channel('c0')]);
    final first = DateTime(2026, 9, 11, 10);
    final next = first.add(const Duration(days: 1));
    final oldPage = holdSportsAt(next);
    final newPage = holdListings(GuideFilter.kids);
    final vm = await loadGuide(filter: sportsFilter, windowStart: first);
    final reload = vm.setDate(next);
    await pumpEventQueue();
    vm.setFilter(GuideFilter.kids);
    await pumpEventQueue();
    oldPage.complete({
      'Items': [_program('old-sports', 'c0', isSports: true)],
    });
    await pumpEventQueue();
    final stateBeforeKids = vm.state;

    newPage.complete({
      'Items': [_program('kids', 'c0', start: next, isKids: true)],
    });
    await reload;
    await pumpEventQueue();

    expect(stateBeforeKids, GuideState.loading);
    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c0').single.id, 'kids');
  });

  for (final oldPageFails in [false, true]) {
    test(
      'a date reload hands off from Sports to a channel group (fails: $oldPageFails)',
      () async {
        final api = stubGroups(_numberedChannels(2), groups: {
          'c0': {'Other'},
          'c1': {'Local'},
        });
        final first = DateTime(2026, 9, 11, 10);
        final next = first.add(const Duration(days: 1));
        stubListings((ids, window) => _listings(ids, start: window));
        final sportsPage = holdSportsAt(next);
        final vm = await loadGuide(filter: sportsFilter, windowStart: first);
        final reload = vm.setDate(next);
        await pumpEventQueue();
        expect(vm.state, GuideState.loading);
        vm.setFilter(GuideFilter.all, group: 'Local', clearSearch: true);
        await pumpEventQueue();
        expect(vm.state, GuideState.ready);
        expect(vm.programsForChannel('c1').single.startDate, next);

        if (oldPageFails) {
          sportsPage.completeError(TimeoutException('former Sports page'));
        } else {
          sportsPage.complete({
            'Items': [
              _program('former-sports', 'c0', start: next, isSports: true),
            ],
          });
        }
        await reload;

        expect(vm.state, GuideState.ready);
        expect(vm.filterChoice, local);
        expect(vm.filteredChannels.single.id, 'c1');
        expect(vm.programsForChannel('c1').single.startDate, next);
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
        final first = DateTime(2026, 9, 11, 10);
        final next = first.add(const Duration(days: 1));
        var pageUnavailable = true;
        var holdResumedPage = sortDuringResume;
        final resumed = Completer<Map<String, dynamic>>();
        final ordinaryPages = <String>[];
        stubListings((ids, window) {
          if (window == first && ids.length == 1 && ids.single == 'c400') {
            throw TimeoutException('first search');
          }
          if (window == next && ids.length > 1) {
            ordinaryPages.add(ids.first);
            if (pageUnavailable && ids.first == 'c200') {
              throw TimeoutException('second Sports page');
            }
            if (holdResumedPage && !pageUnavailable && ids.first == 'c200') {
              holdResumedPage = false;
              return resumed.future;
            }
          }
          return {
            'Items': [
              for (final id in ids)
                if ((window == first && id != 'c400') ||
                    (window == next &&
                        (id == 'c200' || (firstPageHasMatch && id == 'c0'))))
                  _program('sports-$id', id, start: window, isSports: true),
            ],
          };
        }, category: GuideFilter.sports);
        final vm = await loadGuide(filter: sportsFilter, windowStart: first);
        await searchFor(vm, 'Ch c400');
        expect(vm.state, GuideState.error);
        await vm.retry(windowStart: next);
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
        expect(vm.filteredChannels.map((channel) => channel.id), [
          if (firstPageHasMatch) 'c0',
          'c200',
        ]);
      },
    );
  }

  test('changing groups keeps a pending schedule page', () async {
    stubGroups([_channel('c1'), _channel('c2')], groups: {'c1': {'Local'}});
    final page = Completer<Map<String, dynamic>>();
    final first = DateTime.utc(2026, 9, 11, 10);
    final next = first.add(const Duration(hours: 1));
    var nextPageRequests = 0;
    stubListings((_, start) {
      if (start == next) {
        nextPageRequests++;
        return page.future;
      }
      return {
        'Items': [_program('old', 'c1', start: first)],
      };
    });
    final vm = await loadGuide(windowStart: first);
    expect(vm.programsForChannel('c1').single.id, 'old');

    final move = vm.setWindowStart(next);
    vm.setFilter(GuideFilter.all, group: 'Local');
    page.complete({
      'Items': [_program('new', 'c1', start: next)],
    });
    await move;
    await pumpEventQueue();

    expect(vm.filteredChannels.single.id, 'c1');
    expect(vm.programsForChannel('c1').single.id, 'new');
    expect(nextPageRequests, 1);
  });

  test('Retry recovers an opening category failure with a new Search query', () async {
    _stubChannels(liveTv, _numberedChannels(201));
    var offline = true;
    stubListings((ids, _) {
      if (offline) throw TimeoutException('first Sports page');
      return _listings(ids, sports: true);
    }, category: GuideFilter.sports);
    final vm = await loadGuide(filter: sportsFilter);
    expect(vm.state, GuideState.error);
    vm.setChannelQuery('Ch c200');
    offline = false;
    await vm.retry();

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.single.id, 'c200');
    expect(vm.programsForChannel('c200').single.id, 'p-c200');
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
      vm.setFilter(filter);
      await pumpEventQueue();
      expect(vm.hasProgramsFor('c350'), isFalse);
      offline = true;
      await searchFor(vm, 'Ch c350');
      expect(vm.state, GuideState.error);
      expect(vm.categorySearchPending, isFalse);
      if (!sports) expect(vm.filteredChannels.single.id, 'c350');

      offline = false;
      final window = vm.windowStart;
      await vm.retry();
      expect(vm.state, GuideState.ready);
      expect(vm.windowStart, window);
      expect(searchWindows, [window, window]);
      expect(vm.filter, filter);
      expect(vm.filteredChannels.single.id, 'c350');
      expect(vm.programsForChannel('c350').single.id, 'p-c350');
    });
  }

  for (final filter in [GuideFilter.all, GuideFilter.favorites]) {
    test('Retry fetches only the failed $filter search page', () async {
      final channels = _numberedChannels(51);
      for (final channel in channels) {
        channel['UserData'] = {'IsFavorite': true};
      }
      _stubChannels(liveTv, [...channels, _channel('other')]);
      final requests = <List<String>>[];
      when(() => _guide(liveTv)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        requests.add(ids);
        if (requests.length == 2) throw TimeoutException('later search page');
        return _listings(ids);
      });
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      vm.setChannelQuery('Ch c');
      await vm.load();
      vm.setFilter(filter);
      await pumpEventQueue();
      await vm.loadMorePrograms();
      expect(vm.state, GuideState.error);

      await vm.retry();
      expect(requests.skip(1), [
        ['c50'],
        ['c50'],
      ]);
      expect(vm.state, GuideState.ready);
      expect(vm.filter, filter);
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

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels, isEmpty);
    verifyNever(() => _guide(liveTv));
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

  test('an obsolete first-page failure does not hide the active search', () async {
    _stubChannels(liveTv, _numberedChannels(60));
    final first = Completer<Map<String, dynamic>>();
    final started = Completer<void>();
    final requests = <List<String>>[];
    stubListings((ids, _) {
      requests.add(ids);
      if (requests.length == 1) {
        started.complete();
        return first.future;
      }
      return {'Items': [_program('match', 'c59')]};
    });
    final vm = makeGuide();

    final loading = vm.load();
    await started.future;
    vm.setChannelQuery('Ch c59');
    first.completeError(StateError('obsolete listings request'));
    await loading;

    expect(requests.last, ['c59']);
    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.single.id, 'c59');
    expect(vm.programsForChannel('c59').single.id, 'match');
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

  test(
    'a window move during searched re-entry waits for the new lineup',
    () async {
      final start = DateTime.utc(2026, 9, 11, 10);
      final returning = start.add(const Duration(hours: 1));
      final next = returning.add(const Duration(minutes: 30));
      var clock = start;
      _stubChannels(liveTv, [_channel('c0')]);
      final requests = <(DateTime, List<String>)>[];
      stubListings((ids, window) {
        requests.add((window, ids));
        return _listings(ids, sports: true, start: window);
      });
      final vm = makeGuide(now: () => clock, filter: sportsFilter);
      vm.setChannelQuery('Ch');
      await vm.load(windowStart: start);
      requests.clear();

      final lineup = Completer<Map<String, dynamic>>();
      when(
        () => liveTv.getChannels(
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((_) => lineup.future);
      clock = returning;
      final reentry = vm.reloadIfStale(windowStart: returning);
      await pumpEventQueue();
      await vm.setWindowStart(next, livePosition: true);
      final earlyRequests = List.of(requests);
      lineup.complete({
        'Items': [_channel('c9')],
      });
      await reentry;

      expect(earlyRequests, isEmpty);
      expect(requests.map((request) => request.$1), everyElement(next));
      expect(requests.expand((request) => request.$2).toSet(), {'c9'});
      expect(vm.filteredChannels.single.id, 'c9');
    },
  );

  test(
    'a playback-only station loads listings in the current carousel window',
    () async {
      var now = DateTime.utc(2026, 9, 11, 10);
      _stubChannels(liveTv, [_channel('c0')]);
      final requests = <(DateTime, List<String>)>[];
      stubListings((ids, from) {
        requests.add((from, ids));
        return _listings(ids, start: from);
      });
      final vm = makeGuide(now: () => now);
      await vm.load(windowStart: now, initialChannelIds: ['c0', 'cold']);
      expect(requests.single.$2, ['c0', 'cold']);
      expect(vm.unfilteredProgramsForChannel('cold').single.id, 'p-cold');
      requests.clear();
      now = now.add(const Duration(hours: 8));

      await vm.ensureProgramsForChannels(['new'], fromPlaybackLineup: true);

      final (from, ids) = requests.single;
      expect(from, now.subtract(LiveTvGuideViewModel.rollingRefreshLookback));
      expect(ids, ['new']);
      expect(vm.unfilteredProgramsForChannel('new').single.id, 'p-new');
    },
  );

  test('moving the live window replaces a pending first category page', () async {
    final start = DateTime.utc(2026, 9, 11, 10);
    final next = start.add(const Duration(hours: 1));
    _stubChannels(liveTv, [_channel('c0')]);
    final oldPage = Completer<Map<String, dynamic>>();
    final nextPage = Completer<Map<String, dynamic>>();
    final starts = <DateTime>[];
    stubListings((_, date) {
      starts.add(date);
      return date == start ? oldPage.future : nextPage.future;
    }, category: GuideFilter.sports);
    final vm = makeGuide(filter: sportsFilter);
    final opening = vm.load(windowStart: start);
    await pumpEventQueue();
    expect(starts, [start]);

    final moving = vm.setWindowStart(next, livePosition: true);
    await pumpEventQueue();
    expect(starts, [start, next]);
    oldPage.complete(_listings(['c0'], sports: true, start: start));
    await opening;
    expect(vm.state, GuideState.loading);
    nextPage.complete(_listings(['c0'], sports: true, start: next));
    await moving;

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.single.id, 'c0');
    expect(vm.programsForChannel('c0').single.startDate.toUtc(), next);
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
      final batchSizes = <int>[];
      stubListings((ids, _) {
        batchSizes.add(ids.length);
        return {
          'Items': [for (final id in ids) _program('p-$id', id, isPremiere: true)],
        };
      });
      final vm = await loadGuide(filter: (GuideFilter.premiere, null), sortBy: ChannelSortBy.number);
      expect(batchSizes, [50]);
      batchSizes.clear();

      await searchFor(vm, 'Target');

      expect(batchSizes, [50, 50, 50, 50]);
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
          final requests = <List<String>>[];
          stubListings((ids, _) {
            requests.add(ids);
            if (requests.length == 1) {
              return _listings(ids.take(24), sports: true);
            }
            if (requests.length == 2) return older.future;
            return {
              'Items': [_program('new', 'c350', isSports: true)],
            };
          }, category: GuideFilter.sports);
          final vm = await loadGuide();
          vm.setFilter(GuideFilter.sports);
          await pumpEventQueue();

          final page = olderIsPage ? vm.loadMorePrograms() : null;
          if (!olderIsPage) vm.setChannelQuery('c350');
          await pumpEventQueue();
          expect(requests[1], contains('c350'));

          await searchFor(vm, 'Ch c350');
          expect(requests.last, ['c350']);
          expect(vm.filteredChannels.single.id, 'c350');
          expect(vm.programsForChannel('c350').single.id, 'new');

          older.complete({
            'Items': [_program('old', 'c350', isSports: true)],
          });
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

    for (final searchBeforeMove in [true, false]) {
      test('category search reads listings in the new window '
          '(search already active: $searchBeforeMove)', () async {
        final first = DateTime.utc(2026, 9, 11, 10);
        final next = first.add(const Duration(hours: 1));
        _stubChannels(liveTv, [_channel('c1'), _channel('c2')]);
        stubListings(
          (ids, start) => _listings(ids, start: start, sports: true),
          category: GuideFilter.sports,
        );
        final vm = await loadGuide(filter: sportsFilter, windowStart: first);
        expect(vm.programsForChannel('c1').single.startDate.toUtc(), first);

        if (searchBeforeMove) vm.setChannelQuery('Ch c1');
        await vm.setWindowStart(next);
        if (!searchBeforeMove) vm.setChannelQuery('Ch c1');
        await pumpEventQueue();

        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.single.id, 'c1');
        expect(vm.programsForChannel('c1').single.startDate.toUtc(), next);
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
        final start = DateTime.utc(2026, 9, 11, 10);
        final next = start.add(const Duration(hours: 1));
        _stubChannels(liveTv, [_channel('c0')]);
        final pending = Completer<Map<String, dynamic>>();
        var requests = 0;
        stubListings((_, window) {
          if (++requests == 2) return pending.future;
          final listing = _program('sports', 'c0', start: window, isSports: true);
          return {'Items': [window == next ? recorded(listing) : listing]};
        }, category: GuideFilter.sports);
        final vm = await loadGuide(filter: sportsFilter, windowStart: start);

        final refresh = vm.recordingChanged();
        await pumpEventQueue();
        await vm.setWindowStart(next);
        if (fails) {
          pending.completeError(TimeoutException('old recording window'));
        } else {
          pending.complete({'Items': []});
        }
        await refresh;

        expect(requests, 2);
        expect(vm.filteredChannels.single.id, 'c0');
        expect(vm.windowStart, next);
        expect(vm.state, GuideState.ready);
        await vm.reloadIfRecordingsChanged();
        expect(requests, 3);
        expect(vm.programsForChannel('c0').single.startDate.toUtc(), next);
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
