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
    ),
  ).thenAnswer((_) async => {'Items': channels});
}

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

  test(
    'search picks a starting channel and keeps the full group for surfing',
    () async {
      final api = _GroupedLiveTvApi();
      when(() => client.liveTvApi).thenReturn(api);
      when(() => _guide(api)).thenAnswer((_) async => {'Items': <dynamic>[]});
      when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => ChannelGroupLineup(
          const {
            '1': {'Local'},
            '2': {'Other'},
            '3': {'Local'},
          },
          channels: [
            for (final id in ['1', '2', '3']) _channel(id, number: '10$id'),
          ],
        ),
      );
      final vm = LiveTvGuideViewModel(client, includeChannelGroups: true);
      addTearDown(vm.dispose);
      await vm.load();

      expect(vm.availableGroups, ['Local', 'Other']);
      expect(vm.channelCountForGroup('Local'), 2);
      vm.setFilter(GuideFilter.all, group: 'Local');
      vm.setChannelQuery('103');
      expect(vm.filteredChannels.single.id, '3');
      expect(vm.surfingChannels.map((c) => c.id), ['1', '3']);
      vm.setChannelQuery('102');
      expect(vm.filteredChannels, isEmpty);
      expect(vm.surfingChannels.map((c) => c.id), ['1', '3']);
      await pumpEventQueue();
    },
  );

  test('a partial response keeps confirmed groups, and a timeout falls back to All Channels', () async {
    final api = _GroupedLiveTvApi();
    final channels = [_channel('1'), _channel('2')];
    final group = ChannelGroupLineup(const {
      '1': {'Local'},
    }, channels: channels);
    final partial = ChannelGroupLineup(
      const {
        '1': {'Local'},
        'private': {'Hidden'},
      },
      channels: [channels.first, _channel('private')],
      partial: true,
      unresolvedChannelIds: const {'2'},
    );
    final replies = <Object>[
      group,
      partial,
      TimeoutException('Moonbase'),
      group,
    ].iterator;
    when(() => client.liveTvApi).thenReturn(api);
    _stubChannels(api, channels);
    when(() => _guide(api)).thenAnswer((_) async => {'Items': <dynamic>[]});
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async {
      replies.moveNext();
      final reply = replies.current;
      if (reply is TimeoutException) throw reply;
      return reply as ChannelGroupLineup;
    });
    final vm = LiveTvGuideViewModel(client, includeChannelGroups: true);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setFilter(GuideFilter.all, group: 'Local');
    expect(vm.filteredChannels.single.id, '1');
    await vm.load();
    expect(vm.selectedGroup, 'Local');
    expect(vm.availableGroups, ['Local']);
    expect(vm.channelCountForGroup('Local'), 1);
    expect(vm.filteredChannels.single.id, '1');

    vm.setFilter(GuideFilter.all);
    expect(vm.filteredChannels.map((c) => c.id), ['1', '2']);
    expect(vm.groupsForChannel('2'), isEmpty);
    vm.setFilter(GuideFilter.all, group: 'Local');

    await vm.load();
    expect(vm.selectedGroup, isNull);
    expect(vm.availableGroups, isEmpty);
    expect(vm.filteredChannels.map((c) => c.id), ['1', '2']);
    await vm.load();
    expect(vm.availableGroups, ['Local']);
  });

  test('changing groups keeps a pending schedule page', () async {
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => ChannelGroupLineup(
        const {'c1': {'Local'}},
        channels: [_channel('c1'), _channel('c2')],
      ),
    );
    final page = Completer<Map<String, dynamic>>();
    final first = DateTime.utc(2026, 9, 11, 10);
    final next = first.add(const Duration(hours: 1));
    when(() => _guide(api)).thenAnswer(
      (invocation) async {
        if (invocation.namedArguments[#startDate] == next) return page.future;
        return {'Items': [_program('old', 'c1', start: first)]};
      },
    );
    final vm = LiveTvGuideViewModel(client, includeChannelGroups: true);
    addTearDown(vm.dispose);
    await vm.load(windowStart: first);
    expect(vm.programsForChannel('c1').single.id, 'old');

    final move = vm.setWindowStart(next);
    vm.setFilter(GuideFilter.all, group: 'Local');
    page.complete({'Items': [_program('new', 'c1', start: next)]});
    await move;
    await pumpEventQueue();

    expect(vm.filteredChannels.single.id, 'c1');
    expect(vm.programsForChannel('c1').single.id, 'new');
  });

  test('a failed channel search keeps the query for Retry', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
    ]);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    expect(vm.hasProgramsFor('c110'), isFalse);
    when(() => _guide(liveTv)).thenThrow(Exception('offline'));

    vm.setChannelQuery('Ch c110');
    await pumpEventQueue();
    expect(vm.state, GuideState.error);
    expect(vm.filteredChannels.single.id, 'c110');

    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('p110', 'c110')],
    });
    await vm.load();
    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.single.id, 'c110');
    expect(vm.programsForChannel('c110').single.id, 'p110');
  });

  test('a successful sort reload clears the earlier listing error', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
    ]);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    when(() => _guide(liveTv)).thenThrow(Exception('offline'));

    vm.setChannelQuery('Ch c110');
    await pumpEventQueue();
    expect(vm.state, GuideState.error);

    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('p110', 'c110')],
    });
    vm.setSortBy(ChannelSortBy.favoritesFirst);
    await pumpEventQueue();

    expect(vm.programsForChannel('c110').single.id, 'p110');
    expect(vm.state, GuideState.ready);
  });

  for (final oldPageFails in [false, true]) {
    test('a search entered during loading requests the matching channel (old page fails: $oldPageFails)', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
      ]);
      final firstPage = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv)).thenAnswer((invocation) async {
        if (_requestedIds(invocation).contains('c110')) {
          return {'Items': [_program('p110', 'c110')]};
        }
        return firstPage.future;
      });
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      final load = vm.load();
      await pumpEventQueue();
      vm.setChannelQuery('Ch c110');
      if (oldPageFails) {
        firstPage.completeError(Exception('offline'));
      } else {
        firstPage.complete({'Items': <dynamic>[]});
      }
      await load;

      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c110').single.id, 'p110');
    });
  }

  for (final action in ['changing groups', 'clearing search']) {
    test('a failed request after $action can be retried', () async {
      final api = _GroupedLiveTvApi();
      when(() => client.liveTvApi).thenReturn(api);
      when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => ChannelGroupLineup(
          const {'c110': {'Local'}},
          channels: [for (var i = 0; i < 120; i++) _channel('c$i', number: '$i')],
        ),
      );
      when(() => _guide(api)).thenAnswer((_) async => {'Items': <dynamic>[]});
      final vm = LiveTvGuideViewModel(client, includeChannelGroups: true);
      addTearDown(vm.dispose);
      if (action == 'clearing search') vm.setChannelQuery('Ch c110');
      await vm.load();
      when(() => _guide(api)).thenThrow(Exception('offline'));

      if (action == 'changing groups') {
        vm.setFilter(GuideFilter.all, group: 'Local');
      } else {
        vm.setChannelQuery('');
      }
      await pumpEventQueue();
      expect(vm.state, GuideState.error);

      when(() => _guide(api)).thenAnswer((_) async => {'Items': <dynamic>[]});
      await vm.retry();
      expect(vm.state, GuideState.ready);
      expect(vm.hasProgramsFor(action == 'changing groups' ? 'c110' : 'c0'), isTrue);
      verify(() => api.getChannelGroups(userId: 'user')).called(
        action == 'changing groups' ? 1 : 2,
      );
    });
  }

  test('an earlier listing error does not hide a different filter', () async {
    _stubChannels(liveTv, [_channel('c0'), _channel('c1')]);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    vm.setChannelQuery('Ch c1');
    await vm.load();
    when(() => _guide(liveTv)).thenThrow(Exception('offline'));
    vm.setChannelQuery('');
    await pumpEventQueue();
    expect(vm.state, GuideState.error);

    when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
      _serverFiltered((_) => true),
    );
    vm.setFilter(GuideFilter.sports);
    await pumpEventQueue();
    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.map((c) => c.id), ['c0', 'c1']);
  });

  test('a pending All Channels error cannot hide a loaded category', () async {
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => ChannelGroupLineup(
        const {'c0': {'Local'}},
        channels: [_channel('c0'), _channel('c1')],
      ),
    );
    final allChannels = Completer<Map<String, dynamic>>();
    when(() => _guide(api)).thenAnswer((invocation) async {
      if (_requestedIds(invocation).contains('c1')) return allChannels.future;
      return {'Items': <dynamic>[]};
    });
    when(() => _guide(api, category: GuideFilter.sports)).thenAnswer(
      _serverFiltered((_) => true),
    );
    final vm = LiveTvGuideViewModel(
      client,
      includeChannelGroups: true,
      initialFilter: (GuideFilter.all, 'Local'),
    );
    addTearDown(vm.dispose);
    await vm.load();
    expect(vm.filteredChannels.single.id, 'c0');

    vm.setFilter(GuideFilter.all);
    await pumpEventQueue();
    vm.setFilter(GuideFilter.sports);
    await pumpEventQueue();
    expect(vm.state, GuideState.ready);

    allChannels.completeError(Exception('All Channels offline'));
    await pumpEventQueue();

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.map((c) => c.id), ['c0', 'c1']);
  });

  for (final switchToFavorites in [false, true]) {
    test('an opening All Channels failure follows the current filter (Favorites: $switchToFavorites)', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i < 60; i++)
          _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 51},
      ]);
      final ordinaryPage = Completer<Map<String, dynamic>>();
      final requests = <List<String>>[];
      when(() => _guide(liveTv)).thenAnswer((invocation) {
        final ids = _requestedIds(invocation);
        requests.add(ids);
        if (ids.length == 1 && ids.single == 'c51') {
          return Future.value({'Items': [_program('favorite', 'c51')]});
        }
        return ordinaryPage.future;
      });
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      final opening = vm.load();
      await pumpEventQueue();
      expect(requests.single, hasLength(50));
      if (switchToFavorites) vm.setFilter(GuideFilter.favorites);

      ordinaryPage.completeError(TimeoutException('first All Channels page'));
      await opening;

      if (switchToFavorites) {
        expect(vm.state, GuideState.ready);
        expect(requests, hasLength(2));
        expect(requests.last, ['c51']);
        expect(vm.programsForChannel('c51').single.id, 'favorite');
      } else {
        expect(vm.state, GuideState.error);
        expect(requests, hasLength(1));
      }
    });
  }

  test('opening Favorites asks for the late favorite without an ordinary page', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 60; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 51},
    ]);
    final requestedPages = <List<String>>[];
    when(() => _guide(liveTv)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      requestedPages.add(ids);
      if (ids.length != 1 || ids.single != 'c51') {
        throw TimeoutException('unrelated All Channels page');
      }
      return {'Items': [_program('favorite', 'c51')]};
    });
    final vm = LiveTvGuideViewModel(
      client,
      initialFilter: (GuideFilter.favorites, null),
    );
    addTearDown(vm.dispose);

    await vm.load();

    expect(vm.state, GuideState.ready);
    expect(requestedPages, [['c51']]);
    expect(vm.programsForChannel('c51').single.id, 'favorite');
  });

  for (final removeFavorite in [false, true]) {
    test('Favorites opening reports only a failure still visible (removed: $removeFavorite)', () async {
      _stubChannels(liveTv, [
        _channel('favorite')..['UserData'] = {'IsFavorite': true},
      ]);
      final pending = Completer<Map<String, dynamic>>();
      var requested = false;
      when(() => _guide(liveTv)).thenAnswer((call) {
        expect(_requestedIds(call), ['favorite']);
        requested = true;
        return pending.future;
      });
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.favorites, null),
      );
      addTearDown(vm.dispose);

      final load = vm.load();
      await pumpEventQueue();
      expect(requested, isTrue);
      if (removeFavorite) {
        userDataSync.publish('favorite', {'IsFavorite': false});
        vm.syncChannelUserData();
        expect(vm.filteredChannels, isEmpty);
      }
      pending.completeError(TimeoutException('favorite listings'));
      await load;

      expect(vm.state, removeFavorite ? GuideState.ready : GuideState.error);
      expect(vm.filteredChannels.isEmpty, removeFavorite);
    });
  }

  test('opening Favorites follows a new query after an earlier one fails', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 60; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': true},
    ]);
    final oldQuery = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      final ids = _requestedIds(invocation);
      if (ids.contains('c50')) return oldQuery.future;
      return {
        'Items': [for (final id in ids) _program('p-$id', id)],
      };
    });
    final vm = LiveTvGuideViewModel(
      client,
      initialFilter: (GuideFilter.favorites, null),
    );
    addTearDown(vm.dispose);
    vm.setChannelQuery('Ch');
    final opening = vm.load();
    await pumpEventQueue();
    expect(vm.state, GuideState.loading);
    expect(vm.hasProgramsFor('c49'), isTrue);

    vm.setChannelQuery('Ch c59');
    oldQuery.completeError(Exception('old Favorites search offline'));
    await opening;

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.single.id, 'c59');
    expect(vm.programsForChannel('c59').single.id, 'p-c59');
  });

  test('removing a searched favorite restarts a pending listing page', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': true},
    ]);
    final library = _MockUserLibraryApi();
    when(() => client.userLibraryApi).thenReturn(library);
    when(() => library.unmarkFavorite('c0')).thenAnswer((_) async {});
    final pendingPage = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      final ids = _requestedIds(invocation);
      if (ids.contains('c51')) return pendingPage.future;
      return {'Items': <dynamic>[]};
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setChannelQuery('Ch');
    await pumpEventQueue();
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

  test('clearing Favorites search offers Retry if an unloaded favorite fails', (
  ) async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')
          ..['UserData'] = {'IsFavorite': i == 0 || i == 110},
    ]);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setChannelQuery('Ch c0');
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(vm.filteredChannels.single.id, 'c0');

    when(() => _guide(liveTv)).thenThrow(Exception('favorite listings offline'));
    vm.setFilter(GuideFilter.favorites, clearSearch: true);
    await pumpEventQueue();
    expect(vm.state, GuideState.error);

    when(() => _guide(liveTv)).thenAnswer((_) async => {
      'Items': [_program('favorite', 'c110')],
    });
    await vm.load();
    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c110').single.id, 'favorite');
  });

  test('clearing the search field loads newly visible favorites', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')
          ..['UserData'] = {'IsFavorite': i == 0 || i == 110},
    ]);
    when(() => _guide(liveTv)).thenAnswer((invocation) async => {
      'Items': [
        if (_requestedIds(invocation).contains('c110'))
          _program('favorite', 'c110'),
      ],
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setChannelQuery('Ch c0');
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(vm.hasProgramsFor('c110'), isFalse);

    vm.setChannelQuery('');
    await pumpEventQueue();

    expect(vm.filteredChannels.map((c) => c.id), ['c0', 'c110']);
    expect(vm.programsForChannel('c110').single.id, 'favorite');
  });

  test('a successful old All Channels page leaves Favorites Retry visible', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')
          ..['UserData'] = {'IsFavorite': i == 0 || i == 110},
    ]);
    final oldPage = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      final ids = _requestedIds(invocation);
      if (ids.contains('c50')) return oldPage.future;
      if (ids.contains('c110')) throw Exception('favorite listings offline');
      return {'Items': <dynamic>[]};
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    final scrolling = vm.loadMorePrograms();
    await pumpEventQueue();
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(vm.state, GuideState.error);

    oldPage.complete({'Items': <dynamic>[]});
    await scrolling;

    expect(vm.state, GuideState.error);
    expect(vm.hasProgramsFor('c110'), isFalse);
  });

  test('a failed shared page in Favorites waits for Retry', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 60},
    ]);
    final oldPage = Completer<Map<String, dynamic>>();
    var requestsForFavorite = 0;
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      if (!_requestedIds(invocation).contains('c60')) return {'Items': []};
      if (++requestsForFavorite == 1) return oldPage.future;
      return {
        'Items': [_program('favorite', 'c60')],
      };
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    final scrolling = vm.loadMorePrograms();
    await pumpEventQueue();

    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(requestsForFavorite, 1);
    oldPage.completeError(Exception('All Channels offline'));
    await scrolling;
    await pumpEventQueue();

    expect(requestsForFavorite, 1);
    expect(vm.state, GuideState.error);

    await vm.load();

    expect(requestsForFavorite, 2);
    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c60').single.id, 'favorite');
  });

  test('a failed shared request in Favorites search waits for Retry', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 110},
    ]);
    final pendingFavorite = Completer<Map<String, dynamic>>();
    var requests = 0;
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      if (!_requestedIds(invocation).contains('c110')) {
        return {'Items': <dynamic>[]};
      }
      if (++requests == 1) return pendingFavorite.future;
      return {
        'Items': [_program('favorite', 'c110')],
      };
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();

    vm.setChannelQuery('Ch c110');
    pendingFavorite.completeError(Exception('favorite offline'));
    await pumpEventQueue();

    expect(requests, 1);
    expect(vm.state, GuideState.error);
    await vm.load();
    expect(requests, 2);
    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c110').single.id, 'favorite');
  });

  test(
    'a favorite sync that supplies the missed listings dismisses Retry',
    () async {
      _stubChannels(liveTv, [
        for (var i = 0; i < 120; i++)
          _channel('c$i', number: '$i')
            ..['UserData'] = {'IsFavorite': i == 110},
      ]);
      var offline = true;
      when(() => _guide(liveTv)).thenAnswer((invocation) async {
        final ids = _requestedIds(invocation);
        if (offline && ids.contains('c110')) {
          throw Exception('favorite offline');
        }
        return {
          'Items': [for (final id in ids) _program('p-$id', id)],
        };
      });
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      await vm.load();
      vm.setFilter(GuideFilter.favorites);
      await pumpEventQueue();
      expect(vm.state, GuideState.error);

      offline = false;
      userDataSync.publish('c111', {'IsFavorite': true});
      vm.syncChannelUserData();
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c110').single.id, 'p-c110');
      expect(vm.programsForChannel('c111').single.id, 'p-c111');
    },
  );

  test('an opening Favorites failure cannot interrupt All Channels', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 110},
    ]);
    final favorite = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      if (_requestedIds(invocation).contains('c110')) return favorite.future;
      return {
        'Items': [_program('first', 'c0')],
      };
    });
    final vm = LiveTvGuideViewModel(
      client,
      initialFilter: (GuideFilter.favorites, null),
    );
    addTearDown(vm.dispose);
    final opening = vm.load();
    await pumpEventQueue();
    expect(vm.state, GuideState.loading);
    expect(vm.hasProgramsFor('c0'), isFalse);

    vm.setFilter(GuideFilter.all);
    favorite.completeError(Exception('superseded Favorites offline'));
    await opening;

    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c0').single.id, 'first');
  });

  test('opening Favorites reports a failed shared listing request', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 60; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 51},
    ]);
    final favorite = Completer<Map<String, dynamic>>();
    final pages = <List<String>>[];
    when(() => _guide(liveTv)).thenAnswer((call) {
      pages.add(_requestedIds(call));
      return favorite.future;
    });
    final vm = LiveTvGuideViewModel(
      client,
      initialFilter: (GuideFilter.favorites, null),
    );
    addTearDown(vm.dispose);
    final opening = vm.load();
    await pumpEventQueue();
    final shared = vm.ensureProgramsForChannels(['c51']);
    await pumpEventQueue();
    expect(pages, [['c51']]);
    expect(vm.state, GuideState.loading);

    favorite.completeError(TimeoutException('shared favorite page'));
    await shared;
    await opening;
    expect(pages, [['c51']]);
    expect(vm.state, GuideState.error);
    expect(vm.filteredChannels.single.id, 'c51');
    expect(vm.hasProgramsFor('c51'), isFalse);
  });

  test('removing the failed favorite clears the visible Retry state', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 110},
    ]);
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      if (_requestedIds(invocation).contains('c110')) {
        throw Exception('favorite offline');
      }
      return {'Items': <dynamic>[]};
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(vm.state, GuideState.error);

    userDataSync.publish('c110', {'IsFavorite': false});
    vm.syncChannelUserData();
    await pumpEventQueue();

    expect(vm.filteredChannels, isEmpty);
    expect(vm.state, GuideState.ready);
  });

  test('sorting can recover a favorite with an earlier listing error', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 60; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 55},
    ]);
    var unavailable = true;
    when(() => _guide(liveTv)).thenAnswer((call) async {
      if (!_requestedIds(call).contains('c55')) return {'Items': <dynamic>[]};
      if (unavailable) throw TimeoutException('favorite listings');
      return {'Items': [_program('favorite', 'c55')]};
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(vm.state, GuideState.error);

    unavailable = false;
    vm.setSortBy(ChannelSortBy.favoritesFirst);
    await pumpEventQueue();

    expect(vm.programsForChannel('c55').single.id, 'favorite');
    expect(vm.state, GuideState.ready);
  });

  test('carousel fallback listings use the requested window after the lineup request fails', () async {
    when(() => liveTv.getChannels(
      sortBy: any(named: 'sortBy'),
      sortOrder: any(named: 'sortOrder'),
      fields: any(named: 'fields'),
      enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
      userId: any(named: 'userId'),
    )).thenThrow(TimeoutException('channel lineup'));
    final now = DateTime(2026, 9, 11, 10, 20);
    final window = DateTime(2026, 9, 11, 10);
    final vm = LiveTvGuideViewModel(client, now: () => now);
    addTearDown(vm.dispose);
    await vm.load(
      window: const Duration(hours: 2),
      initialChannelIds: ['c55'],
      windowStart: window,
      livePosition: true,
    );
    expect(vm.state, GuideState.error);

    vm.includePlaybackChannels(const [
      GuideChannel(id: 'c55', name: 'Channel 55', rawData: {}),
    ]);
    when(() => _guide(liveTv)).thenAnswer((call) async {
      expect(call.namedArguments[#startDate], window);
      expect(call.namedArguments[#endDate], window.add(const Duration(hours: 2)));
      return {'Items': [_program('current', 'c55', start: window)]};
    });
    await vm.ensureProgramsForChannels(['c55']);
    expect(vm.programsForChannel('c55').single.id, 'current');
  });

  for (final changeWindow in [true, false]) {
    test('a failed targeted reload keeps coverage only for its original window ($changeWindow)', () async {
      final first = DateTime(2026, 9, 11, 10);
      final target = changeWindow ? first.add(const Duration(hours: 2)) : first;
      const ids = ['c55'];
      _stubChannels(liveTv, [_channel('c55')]);
      final requestedWindows = <DateTime>[];
      when(() => _guide(liveTv)).thenAnswer((call) async {
        final start = call.namedArguments[#startDate] as DateTime;
        requestedWindows.add(start);
        return {'Items': [_program('programme-${start.hour}', 'c55', start: start)]};
      });
      final vm = LiveTvGuideViewModel(client, now: () => first);
      addTearDown(vm.dispose);
      await vm.load(initialChannelIds: ids, windowStart: first);
      expect(requestedWindows, [first]);

      when(() => liveTv.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
      )).thenThrow(TimeoutException('channel lineup'));
      await vm.load(initialChannelIds: ids, windowStart: target);
      expect(vm.state, GuideState.error);
      expect(vm.channelForId('c55'), isNotNull);

      await vm.ensureProgramsForChannels(ids);

      expect(requestedWindows, changeWindow ? [first, target] : [first]);
      expect(vm.programsForChannel('c55').single.startDate, target);
    });
  }

  test('a removed favorite cannot put the empty filter into Error', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 110},
    ]);
    final pendingFavorite = Completer<Map<String, dynamic>>();
    var requests = 0;
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      if (_requestedIds(invocation).contains('c110')) {
        requests++;
        return pendingFavorite.future;
      }
      return {'Items': <dynamic>[]};
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(requests, 1);

    userDataSync.publish('c110', {'IsFavorite': false});
    vm.syncChannelUserData();
    pendingFavorite.completeError(Exception('removed favorite offline'));
    await pumpEventQueue();

    expect(vm.filteredChannels, isEmpty);
    expect(vm.state, GuideState.ready);
    expect(requests, 1);
  });

  test('unrelated pages cannot dismiss Retry for an unloaded favorite', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++)
        _channel('c$i', number: '$i')..['UserData'] = {'IsFavorite': i == 110},
    ]);
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      if (_requestedIds(invocation).contains('c110')) {
        throw Exception('favorite listings offline');
      }
      return {'Items': <dynamic>[]};
    });
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(vm.state, GuideState.error);

    await vm.loadMorePrograms();

    expect(vm.state, GuideState.error);
    expect(vm.hasProgramsFor('c110'), isFalse);
  });


  for (final oldCategoryFails in [false, true]) {
    test(
      'an opening category loads its replacement search (old request fails: $oldCategoryFails)',
      () async {
        _stubChannels(liveTv, [
          for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
        ]);
        final category = Completer<Map<String, dynamic>>();
        when(() => _guide(liveTv)).thenAnswer(
          (invocation) async => {
            'Items': [
              if (_requestedIds(invocation).contains('c110'))
                _program('search-hit', 'c110'),
            ],
          },
        );
        when(() => _guide(liveTv, category: GuideFilter.sports))
            .thenAnswer((_) => category.future);
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        final opening = vm.load();
        await pumpEventQueue();
        expect(vm.state, GuideState.loading);

        vm.setFilter(GuideFilter.all);
        vm.setChannelQuery('Ch c110');
        if (oldCategoryFails) {
          category.completeError(Exception('superseded category offline'));
        } else {
          category.complete({'Items': <dynamic>[]});
        }
        await opening;

        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.single.id, 'c110');
        expect(vm.programsForChannel('c110').single.id, 'search-hit');
      },
    );
  }

  for (final switchToAll in [false, true]) {
    test(
      'a Sports opening error belongs to the selected filter (switch to All: $switchToAll)',
      () async {
        _stubChannels(liveTv, [
          for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
        ]);
        final sports = Completer<Map<String, dynamic>>();
        final failure = Exception('Sports listings offline');
        var pageRequests = 0;
        when(() => _guide(liveTv)).thenAnswer((_) async {
          pageRequests++;
          return {'Items': [_program('ordinary', 'c0')]};
        });
        when(() => _guide(liveTv, category: GuideFilter.sports))
            .thenAnswer((_) => sports.future);
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        final opening = vm.load(currentChannelId: 'c0');
        await pumpEventQueue();
        expect(vm.state, GuideState.loading);
        expect(pageRequests, 0);

        if (switchToAll) vm.setFilter(GuideFilter.all);
        sports.completeError(failure);
        await opening;

        expect(pageRequests, switchToAll ? 1 : 0);
        if (switchToAll) {
          expect(vm.state, GuideState.ready);
          expect(vm.programsForChannel('c0').single.id, 'ordinary');
        } else {
          expect(vm.state, GuideState.error);
          expect(vm.error, same(failure));
        }
      },
    );
  }

  for (final oldFails in [false, true]) {
    test(
      'the category selected during opening owns the guide state (old request fails: $oldFails)',
      () async {
        _stubChannels(liveTv, [_channel('c1')]);
        final oldCategory = Completer<Map<String, dynamic>>();
        final newCategory = Completer<Map<String, dynamic>>();
        when(() => _guide(liveTv, category: GuideFilter.sports))
            .thenAnswer((_) => oldCategory.future);
        when(() => _guide(liveTv, category: GuideFilter.kids))
            .thenAnswer((_) => newCategory.future);
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        final opening = vm.load();
        await pumpEventQueue();
        vm.setFilter(GuideFilter.kids);
        await pumpEventQueue();
        final kids = {
          'Items': [_program('kids', 'c1', isKids: true)],
        };

        if (oldFails) {
          newCategory.complete(kids);
          await pumpEventQueue();
          expect(vm.state, GuideState.ready);
          oldCategory.completeError(Exception('Superseded Sports offline'));
          await opening;
        } else {
          oldCategory.complete({
            'Items': [_program('sports', 'c1', isSports: true)],
          });
          await opening;
          expect(vm.state, GuideState.loading);
          newCategory.complete(kids);
          await pumpEventQueue();
        }

        expect(vm.filter, GuideFilter.kids);
        expect(vm.state, GuideState.ready);
        expect(vm.programsForChannel('c1').single.id, 'kids');
      },
    );
  }

  test(
    'sorting an opening Sports guide replaces the original request',
    () async {
      _stubChannels(liveTv, [_channel('c1')]);
      final oldPage = Completer<Map<String, dynamic>>();
      final firstSort = Completer<Map<String, dynamic>>();
      var sportsRequests = 0;
      when(() => _guide(liveTv, category: GuideFilter.sports))
          .thenAnswer((_) async {
            if (++sportsRequests == 1) return oldPage.future;
            if (sportsRequests == 2) return firstSort.future;
            return {
              'Items': [_program('replacement', 'c1', isSports: true)],
            };
          });
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      final opening = vm.load();
      await pumpEventQueue();
      expect(sportsRequests, 1);

      vm.setSortBy(ChannelSortBy.name);
      await pumpEventQueue();
      expect(sportsRequests, 2);
      oldPage.completeError(Exception('superseded opening offline'));
      await opening;

      vm.setSortBy(ChannelSortBy.favoritesFirst);
      await pumpEventQueue();
      expect(sportsRequests, 3);
      firstSort.completeError(Exception('superseded sort offline'));
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c1').single.id, 'replacement');
    },
  );

  test('sorting an opening Sports guide keeps the playing station', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 200; i++) _channel('c$i', number: '$i'),
      {..._channel('playing', number: '200'), 'Name': 'Zed Sports'},
    ]);
    final originalPage = Completer<Map<String, dynamic>>();
    final playingListings = Completer<Map<String, dynamic>>();
    var requests = 0;
    var playingRequests = 0;
    final listings = _serverFiltered((_) => true);
    when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) {
      if (++requests == 1) return originalPage.future;
      if (_requestedIds(call).contains('playing')) {
        playingRequests++;
        return playingListings.future;
      }
      return listings(call);
    });
    final vm = LiveTvGuideViewModel(
      client,
      initialFilter: (GuideFilter.sports, null),
    );
    addTearDown(vm.dispose);
    final opening = vm.load(currentChannelId: 'playing');
    await pumpEventQueue();

    vm.setSortBy(ChannelSortBy.name);
    originalPage.completeError(Exception('superseded opening'));
    await opening;
    await pumpEventQueue();
    expect(playingRequests, 1);
    expect(vm.state, GuideState.loading);

    playingListings.complete({
      'Items': [_program('live-match', 'playing', isSports: true)],
    });
    await pumpEventQueue();
    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.last.id, 'playing');
    expect(vm.programsForChannel('playing').single.id, 'live-match');
  });

  for (final searchWhileOpening in [true, false]) {
    test('a failed playing lookup respects Search during opening ($searchWhileOpening)', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i < 200; i++) _channel('c$i', number: '$i'),
        _channel('playing', number: '200'),
        _channel('wanted', number: '201'),
      ]);
      var playingRequests = 0;
      final openingLookup = Completer<Map<String, dynamic>>();
      final listings = _serverFiltered((_) => true);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) {
        if (_requestedIds(call).contains('playing') && ++playingRequests == 1) {
          return openingLookup.future;
        }
        return listings(call);
      });
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      final opening = vm.load(currentChannelId: 'playing');
      await pumpEventQueue();
      expect(playingRequests, 1);

      if (searchWhileOpening) vm.setChannelQuery('Ch wanted');
      openingLookup.completeError(TimeoutException('playing station'));
      await opening;

      if (searchWhileOpening) {
        expect(vm.state, GuideState.ready);
        expect(playingRequests, 1);
        expect(vm.filteredChannels.single.id, 'wanted');
      } else {
        expect(vm.state, GuideState.error);
        await vm.retry(currentChannelId: 'playing');
        expect(playingRequests, 2);
        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.last.id, 'playing');
      }
    });
  }

  test('opening Sports reads its own listings before any ordinary page', () async {
    _stubChannels(liveTv, [_channel('c0', number: '0')]);
    var ordinaryRequests = 0;
    when(() => _guide(liveTv)).thenAnswer((_) async {
      ordinaryRequests++;
      throw TimeoutException('ordinary listings');
    });
    when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
      (_) async => {'Items': [_program('sports', 'c0', isSports: true)]},
    );
    final vm = LiveTvGuideViewModel(
      client,
      initialFilter: (GuideFilter.sports, null),
    );
    addTearDown(vm.dispose);

    await vm.load();

    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c0').single.id, 'sports');
    expect(ordinaryRequests, 0);

    vm.setFilter(GuideFilter.all);
    await pumpEventQueue();
    expect(ordinaryRequests, 1);
    expect(vm.state, GuideState.error);
  });

  for (final withSearch in [false, true]) {
    test('an opening Sports page failure respects the active search ($withSearch)', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final firstPage = Completer<Map<String, dynamic>>();
      final playingPage = Completer<Map<String, dynamic>>();
      final requests = <List<String>>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          requests.add(ids);
          if (ids.length > 1 && requests.length == 1) return firstPage.future;
          if (ids.singleOrNull == 'c199') return playingPage.future;
          return {
            'Items': [_program('matching-sports', 'c200', isSports: true)],
          };
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      final opening = vm.load(currentChannelId: withSearch ? 'c199' : null);
      await pumpEventQueue();
      expect(requests.single, isNot(contains('c200')));

      if (withSearch) vm.setChannelQuery('Ch c200');
      firstPage.completeError(TimeoutException('opening Sports page'));
      await pumpEventQueue();

      if (withSearch) {
        expect(requests.skip(1), [['c199'], ['c200']]);
        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.single.id, 'c200');
        expect(vm.programsForChannel('c200').single.id, 'matching-sports');

        playingPage.completeError(TimeoutException('playing station'));
        await pumpEventQueue();
        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.single.id, 'c200');
      } else {
        expect(vm.state, GuideState.error);
        expect(requests, hasLength(1));
      }
      await opening;
    });
  }

  test('reopening Sports restarts its canceled opening page', () async {
    _stubChannels(liveTv, [_channel('c1')]);
    final firstPage = Completer<Map<String, dynamic>>();
    final listings = _serverFiltered((_) => true);
    var requests = 0;
    when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
      (call) => ++requests == 1 ? firstPage.future : listings(call),
    );
    final vm = LiveTvGuideViewModel(
      client,
      initialFilter: (GuideFilter.sports, null),
    );
    addTearDown(vm.dispose);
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

  test('a failed later group page can be retried without rereading the first page', () async {
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    final channels = [for (var i = 0; i < 60; i++) _channel('c$i', number: '$i')];
    _stubChannels(api, channels);
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => ChannelGroupLineup({
        for (var i = 0; i < 60; i++) 'c$i': {'Local'},
      }),
    );
    var offline = true;
    final reads = <List<String>>[];
    when(() => _guide(api)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      reads.add(ids);
      if (offline && ids.contains('c50')) throw TimeoutException('Local page');
      return {'Items': [for (final id in ids) _program('p-$id', id)]};
    });
    final vm = LiveTvGuideViewModel(
      client,
      includeChannelGroups: true,
      initialFilter: (GuideFilter.all, 'Local'),
    );
    addTearDown(vm.dispose);

    await vm.load();
    expect(vm.state, GuideState.ready);
    await vm.loadMorePrograms();
    expect(vm.state, GuideState.error);
    expect(vm.hasMorePrograms, isTrue);
    expect(reads, hasLength(2));
    final firstPage = reads.first;
    final laterPage = reads.last;
    expect(firstPage, [for (var i = 0; i < 50; i++) 'c$i']);
    expect(laterPage, [for (var i = 50; i < 60; i++) 'c$i']);

    offline = false;
    await vm.retry();
    expect(reads, [firstPage, laterPage, laterPage]);
    expect(vm.state, GuideState.ready);
    expect(vm.hasMorePrograms, isFalse);
  });

  test('sorting an offline group keeps its Retry state', () async {
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    _stubChannels(api, [
      for (var i = 0; i < 56; i++) _channel('c$i', number: '$i'),
    ]);
    when(() => api.getChannelGroups(userId: 'user'))
        .thenAnswer((_) async => const ChannelGroupLineup({'c55': {'Local'}}));
    var attempts = 0;
    var online = false;
    when(() => _guide(api)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      if (ids.contains('c55')) {
        attempts++;
        if (!online) throw TimeoutException('Local listings');
      }
      return {'Items': [for (final id in ids) _program('p-$id', id)]};
    });
    final vm = LiveTvGuideViewModel(client, includeChannelGroups: true);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setFilter(GuideFilter.all, group: 'Local');
    await pumpEventQueue();
    expect(vm.state, GuideState.error);
    expect(attempts, 1);

    vm.setSortBy(ChannelSortBy.name);
    await pumpEventQueue();
    expect(attempts, 2);
    expect(vm.state, GuideState.error);
    expect(vm.filterChoice, (GuideFilter.all, 'Local'));

    online = true;
    await vm.retry();
    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.single.id, 'c55');
  });

  test('grouped search Retry honors a newer live window', () async {
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    var groupRequests = 0;
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async {
      if (++groupRequests > 1) throw TimeoutException('group lookup');
      return ChannelGroupLineup(
        {for (var i = 0; i < 55; i++) 'c$i': {'Local'}},
        channels: [for (var i = 0; i < 55; i++) _channel('c$i', number: '$i')],
      );
    });
    _stubChannels(api, [for (var i = 0; i < 55; i++) _channel('c$i', number: '$i')]);
    final first = DateTime(2026, 9, 11, 10);
    final next = first.add(const Duration(minutes: 30));
    var failSearch = true;
    final searchWindows = <DateTime>[];
    when(() => _guide(api)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      final window = call.namedArguments[#startDate] as DateTime;
      if (ids.contains('c54')) {
        searchWindows.add(window);
        if (failSearch) throw TimeoutException('group search');
      }
      return {
        'Items': [for (final id in ids) _program('p-$id', id, start: window)],
      };
    });
    final vm = LiveTvGuideViewModel(
      client,
      includeChannelGroups: true,
      initialFilter: (GuideFilter.all, 'Local'),
    );
    addTearDown(vm.dispose);
    await vm.load(windowStart: first);
    vm.setChannelQuery('Ch c54');
    await pumpEventQueue();
    expect(vm.state, GuideState.error);

    failSearch = false;
    await vm.retry(windowStart: next);
    expect(vm.state, GuideState.ready);
    expect(searchWindows, [first, next]);
    expect(groupRequests, 1);
    expect(vm.filterChoice, (GuideFilter.all, 'Local'));
    expect(vm.filteredChannels.single.id, 'c54');
    expect(vm.programsForChannel('c54').single.startDate, next);
  });

  test('Retry reuses a known group after its first listings request fails', () async {
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    var groupRequests = 0;
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer((_) async {
      if (++groupRequests > 1) throw TimeoutException('lineup lookup');
      return ChannelGroupLineup(
        const {'c0': {'Other'}, 'c1': {'Local'}},
        channels: [_channel('c0'), _channel('c1')],
      );
    });
    _stubChannels(api, [_channel('c0'), _channel('c1')]);
    var unavailable = true;
    when(() => _guide(api)).thenAnswer((call) async {
      if (unavailable) throw TimeoutException('initial listing');
      return {
        'Items': [for (final id in _requestedIds(call)) _program('p-$id', id)],
      };
    });
    final vm = LiveTvGuideViewModel(
      client,
      includeChannelGroups: true,
      initialFilter: (GuideFilter.all, 'Local'),
    );
    addTearDown(vm.dispose);
    await vm.load();
    expect(vm.state, GuideState.error);

    unavailable = false;
    await vm.retry();
    expect(vm.state, GuideState.ready);
    expect(groupRequests, 1);
    expect(vm.filterChoice, (GuideFilter.all, 'Local'));
    expect(vm.filteredChannels.single.id, 'c1');
    expect(vm.programsForChannel('c1').single.id, 'p-c1');
  });

  test('a group reports a failed shared listing when entered from Favorites', () async {
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => ChannelGroupLineup(
        const {'c55': {'Local'}},
        channels: [
          for (var i = 0; i < 56; i++)
            {
              ..._channel('c$i', number: '$i'),
              if (i == 55) 'UserData': {'IsFavorite': true},
            },
        ],
      ),
    );
    final pending = Completer<Map<String, dynamic>>();
    var sharedRequests = 0;
    when(() => _guide(api)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      if (ids.contains('c55') && ++sharedRequests == 1) return pending.future;
      return {'Items': [for (final id in ids) _program('p-$id', id)]};
    });
    final vm = LiveTvGuideViewModel(client, includeChannelGroups: true);
    addTearDown(vm.dispose);
    await vm.load();
    vm.setFilter(GuideFilter.favorites);
    await pumpEventQueue();
    expect(sharedRequests, 1);
    vm.setFilter(GuideFilter.all, group: 'Local');
    await pumpEventQueue();
    expect(sharedRequests, 1);

    pending.completeError(TimeoutException('shared listing request'));
    await pumpEventQueue();
    expect(vm.state, GuideState.error);
    await vm.retry();
    expect(vm.state, GuideState.ready);
    expect(vm.filterChoice, (GuideFilter.all, 'Local'));
    expect(vm.programsForChannel('c55').single.id, 'p-c55');
  });

  for (final oldFails in [false, true]) {
    test('a superseded live category search reload cannot change the new category (fails: $oldFails)', () async {
      _stubChannels(liveTv, [_channel('c1')]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      final sports = Completer<Map<String, dynamic>>();
      final movies = Completer<Map<String, dynamic>>();
      var sportsStarted = false;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) {
        if (call.namedArguments[#startDate] == next) {
          sportsStarted = true;
          return sports.future;
        }
        return _serverFiltered((_) => true)(call);
      });
      when(() => _guide(liveTv, category: GuideFilter.movies)).thenAnswer((_) => movies.future);
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      vm.setChannelQuery('Ch c1');
      await pumpEventQueue();
      final liveReload = vm.setWindowStart(next, livePosition: true);
      await pumpEventQueue();
      expect(sportsStarted, isTrue);
      vm.setFilter(GuideFilter.movies, clearSearch: true);
      await pumpEventQueue();

      final moviePage = {
        'Items': [{..._program('movie', 'c1', start: next), 'IsMovie': true}],
      };
      if (oldFails) {
        movies.complete(moviePage);
        await pumpEventQueue();
        expect(vm.state, GuideState.ready);
        sports.completeError(TimeoutException('former Sports window'));
      } else {
        sports.complete({'Items': <dynamic>[]});
      }
      await liveReload;
      expect(vm.state, oldFails ? GuideState.ready : GuideState.loading);
      if (!oldFails) {
        movies.complete(moviePage);
        await pumpEventQueue();
      }
      expect(vm.state, GuideState.ready);
      expect(vm.filter, GuideFilter.movies);
      expect(vm.programsForChannel('c1').single.id, 'movie');
    });
  }

  for (final dateReload in [false, true]) {
    test('sorting a Sports search reload supersedes its failed page (date: $dateReload)', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i < 410; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(dateReload ? const Duration(days: 1) : const Duration(minutes: 30));
      final pending = Completer<Map<String, dynamic>>();
      var newWindowReads = 0;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
        final start = call.namedArguments[#startDate] as DateTime;
        if (start == next && ++newWindowReads == 1) return pending.future;
        return {
          'Items': [
            for (final id in _requestedIds(call))
              _program('sports-$id', id, start: start, isSports: true),
          ],
        };
      });
      final vm = LiveTvGuideViewModel(client, initialFilter: (GuideFilter.sports, null));
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      await vm.loadMorePrograms();
      final browseDepth = vm.programsHighWater;
      expect(browseDepth, greaterThan(200));
      vm.setChannelQuery('Ch c1');
      await pumpEventQueue();

      final oldReload = dateReload
          ? vm.setDate(next)
          : vm.setWindowStart(next, livePosition: true);
      await pumpEventQueue();
      expect(newWindowReads, 1);
      vm.setSortBy(ChannelSortBy.name);
      await pumpEventQueue();
      expect(newWindowReads, greaterThanOrEqualTo(2));
      pending.completeError(TimeoutException('superseded Sports page'));
      await oldReload;

      expect(vm.state, GuideState.ready);
      expect(vm.programsHighWater, greaterThanOrEqualTo(browseDepth));
      expect(vm.programsForChannel('c1').single.startDate, next);
    });
  }

  for (final replaceFilter in [false, true]) {
    test('a search entered during a failed Sports date reload keeps the current filter (replace: $replaceFilter)', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(days: 1));
      final browsePage = Completer<Map<String, dynamic>>();
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        final window = call.namedArguments[#startDate] as DateTime;
        if (window == next && ids.length > 1) return browsePage.future;
        return {
          'Items': [
            for (final id in ids)
              _program('sports-$id', id, start: window, isSports: true),
          ],
        };
      });
      final movieError = TimeoutException('Movies browse page');
      when(() => _guide(liveTv, category: GuideFilter.movies)).thenAnswer((_) async {
        throw movieError;
      });
      final vm = LiveTvGuideViewModel(client, initialFilter: (GuideFilter.sports, null));
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);

      final reload = vm.setDate(next);
      await pumpEventQueue();
      vm.setChannelQuery('Ch c200');
      if (replaceFilter) {
        vm.setFilter(GuideFilter.movies);
        await pumpEventQueue();
        expect(vm.error, same(movieError));
      }
      browsePage.completeError(TimeoutException('Sports browse page'));
      await reload;

      if (replaceFilter) {
        expect(vm.filter, GuideFilter.movies);
        expect(vm.state, GuideState.error);
        expect(vm.error, same(movieError));
      } else {
        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.single.id, 'c200');
        expect(vm.programsForChannel('c200').single.startDate, next);
      }
    });
  }

  test('replacing a Sports search during reload keeps the playing station', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i <= 201; i++) _channel('c$i', number: '$i'),
    ]);
    final first = DateTime(2026, 9, 11, 10);
    final next = first.add(const Duration(days: 1));
    final oldSearch = Completer<void>();
    final playing = Completer<void>();
    var playingReads = 0;
    when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
      final ids = _requestedIds(call);
      final window = call.namedArguments[#startDate] as DateTime;
      if (window == next && ids.singleOrNull == 'c200') {
        if (++playingReads == 1) {
          await oldSearch.future;
        } else {
          await playing.future;
        }
      }
      return {
        'Items': [
          for (final id in ids)
            _program('sports-$id', id, start: window, isSports: true),
        ],
      };
    });
    final vm = LiveTvGuideViewModel(client, initialFilter: (GuideFilter.sports, null));
    addTearDown(vm.dispose);
    await vm.load(windowStart: first);
    vm.setChannelQuery('Ch c200');
    await pumpEventQueue();

    final reload = vm.setDate(next, currentChannelId: 'c200');
    await pumpEventQueue();
    expect(playingReads, 1);
    vm.setChannelQuery('Ch c201', currentChannelId: 'c200');
    oldSearch.complete();
    await pumpEventQueue();

    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.single.id, 'c201');
    expect(playingReads, 2);
    playing.complete();
    await reload;
    await pumpEventQueue();
    expect(vm.surfingChannels.any((channel) => channel.id == 'c200'), isTrue);
    expect(vm.programsForChannel('c200').single.startDate, next);
  });

  for (final withSearch in [false, true]) {
    test('sorting a category reload keeps the playing station (search: $withSearch)', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i < 200; i++) _channel('c$i', number: '$i'),
        _channel('late', number: '200'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(days: 1));
      final originalPage = Completer<Map<String, dynamic>>();
      final stationReads = <DateTime>[];
      var held = false;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        final window = call.namedArguments[#startDate] as DateTime;
        if (window == next && !held) {
          held = true;
          return originalPage.future;
        }
        if (ids.contains('late')) stationReads.add(window);
        return {
          'Items': [
            for (final id in ids)
              _program('sport-$id', id, start: window, isSports: true),
          ],
        };
      });
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first, currentChannelId: 'late');
      if (withSearch) {
        vm.setChannelQuery('Ch c1');
        await pumpEventQueue();
      }

      final reload = vm.setDate(next, currentChannelId: 'late');
      await pumpEventQueue();
      expect(held, isTrue);
      vm.setSortBy(ChannelSortBy.name);
      await pumpEventQueue();
      expect(vm.state, GuideState.ready);
      expect(stationReads, [first, next]);

      originalPage.completeError(TimeoutException('superseded Sports page'));
      await reload;
      expect(vm.state, GuideState.ready);
      expect(vm.surfingChannels.any((channel) => channel.id == 'late'), isTrue);
      expect(vm.programsForChannel('late').single.startDate, next);
    });
  }
  for (final openOnSports in [false, true]) {
    test('search and surfing use the current Sports window (direct: $openOnSports)', () async {
      _stubChannels(liveTv, [_channel('c1'), _channel('c2')]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      final oldPage = Completer<Map<String, dynamic>>();
      var oldStarts = 0;
      var newStarts = 0;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
        if (call.namedArguments[#startDate] == first) {
          oldStarts++;
          return oldPage.future;
        }
        expect(call.namedArguments[#startDate], next);
        newStarts++;
        return {'Items': [_program('new-sports', 'c1', start: next, isSports: true)]};
      });
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (openOnSports ? GuideFilter.sports : GuideFilter.all, null),
      );
      addTearDown(vm.dispose);
      final opening = vm.load(windowStart: first);
      if (!openOnSports) {
        await opening;
        vm.setFilter(GuideFilter.sports);
      }
      await pumpEventQueue();
      expect(oldStarts, 1);
      expect(vm.state, GuideState.loading);

      await vm.setWindowStart(next, livePosition: true);
      vm.setChannelQuery('Ch c1');
      oldPage.complete({
        'Items': [
          for (final id in ['c1', 'c2'])
            _program(
              'old-sports-$id',
              id,
              start: first.subtract(const Duration(minutes: 10)),
              isSports: true,
            ),
        ],
      });
      await opening;
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(newStarts, 1);
      expect(vm.filteredChannels.single.id, 'c1');
      expect(vm.programsForChannel('c1').single.id, 'new-sports');
      expect(vm.surfingChannels.map((channel) => channel.id), ['c1']);
      vm.setChannelQuery('');
      expect(vm.filteredChannels.map((channel) => channel.id), ['c1']);
    });
  }

  for (final (withSearch, oldPageFails) in [
    (true, false),
    (true, true),
    (false, false),
    (false, true),
  ]) {
    test('a Sports reload hands off to Favorites (search: $withSearch, fails: $oldPageFails)', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i < 90; i++)
          {
            ..._channel('c$i', number: '$i'),
            if (i == 80) 'UserData': {'IsFavorite': true},
          },
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(
        withSearch ? const Duration(minutes: 30) : const Duration(days: 1),
      );
      final pendingSports = Completer<Map<String, dynamic>>();
      var requestedNewWindow = false;
      final sports = _serverFiltered((_) => true);
      when(() => _guide(liveTv)).thenAnswer((call) async => {
        'Items': [
          if (_requestedIds(call).contains('c80') &&
              call.namedArguments[#startDate] == next)
            _program('favorite-now', 'c80', start: next),
        ],
      });
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) {
        if (call.namedArguments[#startDate] == next) {
          requestedNewWindow = true;
          return pendingSports.future;
        }
        return sports(call);
      });
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      if (withSearch) {
        vm.setChannelQuery('Ch c10');
        await pumpEventQueue();
      }

      final refresh = withSearch
          ? vm.setWindowStart(next, livePosition: true)
          : vm.setDate(next);
      await pumpEventQueue();
      expect(requestedNewWindow, isTrue);
      vm.setFilter(GuideFilter.favorites, clearSearch: true);
      if (oldPageFails) {
        pendingSports.completeError(TimeoutException('old Sports page'));
      } else {
        pendingSports.complete({'Items': <dynamic>[]});
      }
      await refresh;

      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c80');
      expect(vm.programsForChannel('c80').single.id, 'favorite-now');
    });
  }

  for (final allPageFails in [false, true]) {
    test('an ordinary date reload hands off to Favorites (fails: $allPageFails)', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i < 90; i++)
          {
            ..._channel('c$i', number: '$i'),
            if (i == 80) 'UserData': {'IsFavorite': true},
          },
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(days: 1));
      final pendingAllPage = Completer<Map<String, dynamic>>();
      var allPageStarted = false;
      when(() => _guide(liveTv)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        final window = call.namedArguments[#startDate] as DateTime;
        if (window == next && ids.contains('c0')) {
          allPageStarted = true;
          return pendingAllPage.future;
        }
        return {
          'Items': [
            if (ids.contains('c80'))
              _program('favorite', 'c80', start: window),
          ],
        };
      });
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);

      final reload = vm.setDate(next);
      await pumpEventQueue();
      expect(allPageStarted, isTrue);
      vm.setFilter(GuideFilter.favorites);
      if (allPageFails) {
        pendingAllPage.completeError(TimeoutException('old All Channels page'));
      } else {
        pendingAllPage.complete({'Items': <dynamic>[]});
      }
      await reload;

      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c80');
      expect(vm.programsForChannel('c80').single.startDate, next);
    });
  }
  test('a failed date reload retries the channel search entered during it', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
    ]);
    final first = DateTime(2026, 9, 11, 10);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load(windowStart: first);
    final next = first.add(const Duration(days: 1));
    final oldPage = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      if (_requestedIds(invocation).contains('c110')) {
        expect(invocation.namedArguments[#startDate], next);
        return {'Items': [_program('p110', 'c110', start: next)]};
      }
      return oldPage.future;
    });
    final reload = vm.setDate(next);
    await pumpEventQueue();
    vm.setChannelQuery('Ch c110');
    oldPage.completeError(Exception('offline'));
    await reload;
    expect(vm.state, GuideState.ready);
    final result = vm.programsForChannel('c110').single;
    expect(result.id, 'p110');
    expect(result.startDate, next);
  });


  for (final oldPageFails in [false, true]) {
    test('a date reload hands off from Sports to a channel group (fails: $oldPageFails)', () async {
      final api = _GroupedLiveTvApi();
      when(() => client.liveTvApi).thenReturn(api);
      when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => ChannelGroupLineup(
          const {'c0': {'Other'}, 'c1': {'Local'}},
          channels: [_channel('c0', number: '0'), _channel('c1', number: '1')],
        ),
      );
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(days: 1));
      final sportsPage = Completer<Map<String, dynamic>>();
      final sports = _serverFiltered((_) => true);
      when(() => _guide(api)).thenAnswer((call) async {
        final window = call.namedArguments[#startDate] as DateTime;
        return {
          'Items': [
            for (final id in _requestedIds(call))
              _program('ordinary-$id', id, start: window),
          ],
        };
      });
      when(() => _guide(api, category: GuideFilter.sports)).thenAnswer(
        (call) => call.namedArguments[#startDate] == next
            ? sportsPage.future
            : sports(call),
      );
      final vm = LiveTvGuideViewModel(
        client,
        includeChannelGroups: true,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      final reload = vm.setDate(next);
      await pumpEventQueue();
      expect(vm.state, GuideState.loading);
      vm.setFilter(GuideFilter.all, group: 'Local', clearSearch: true);
      if (oldPageFails) {
        sportsPage.completeError(TimeoutException('former Sports page'));
      } else {
        sportsPage.complete({'Items': <dynamic>[]});
      }
      await reload;

      expect(vm.state, GuideState.ready);
      expect(vm.filterChoice, (GuideFilter.all, 'Local'));
      expect(vm.filteredChannels.single.id, 'c1');
      expect(vm.programsForChannel('c1').single.startDate, next);
      expect(vm.hasProgramsFor('c0'), isFalse);
    });
  }

  for (final oldCategoryFails in [false, true]) {
    test(
      'a date reload loads a search after leaving Sports (old request fails: $oldCategoryFails)',
      () async {
        _stubChannels(liveTv, [
          for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
        ]);
        final first = DateTime(2026, 9, 11, 10);
        final next = first.add(const Duration(days: 1));
        final category = Completer<Map<String, dynamic>>();
        when(() => _guide(liveTv)).thenAnswer(
          (invocation) async => {
            'Items': [
              if (invocation.namedArguments[#startDate] == next &&
                  _requestedIds(invocation).contains('c110'))
                _program('search-hit', 'c110', start: next),
            ],
          },
        );
        final sports = _serverFiltered((_) => true);
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
          (invocation) => invocation.namedArguments[#startDate] == next
              ? category.future
              : sports(invocation),
        );
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        await vm.load(windowStart: first);
        final reload = vm.setDate(next);
        await pumpEventQueue();
        expect(vm.state, GuideState.loading);

        vm.setFilter(GuideFilter.all);
        vm.setChannelQuery('Ch c110');
        if (oldCategoryFails) {
          category.completeError(Exception('old category offline'));
        } else {
          category.complete({'Items': <dynamic>[]});
        }
        await reload;

        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.single.id, 'c110');
        expect(vm.programsForChannel('c110').single.id, 'search-hit');
      },
    );
  }

  test('an old scroll failure does not interrupt the active search', () async {
    _stubChannels(liveTv, [
      for (var i = 0; i < 120; i++) _channel('c$i', number: '$i'),
    ]);
    final vm = LiveTvGuideViewModel(client);
    addTearDown(vm.dispose);
    await vm.load();
    final oldPage = Completer<Map<String, dynamic>>();
    when(() => _guide(liveTv)).thenAnswer((invocation) async {
      if (_requestedIds(invocation).contains('c110')) {
        return {'Items': [_program('p110', 'c110')]};
      }
      return oldPage.future;
    });
    final scroll = vm.loadMorePrograms();
    await pumpEventQueue();
    vm.setChannelQuery('Ch c110');
    oldPage.completeError(Exception('offline'));
    await scroll;
    await pumpEventQueue();
    expect(vm.state, GuideState.ready);
    expect(vm.programsForChannel('c110').single.id, 'p110');
  });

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
      ),
    ).thenAnswer((_) async => {'Items': channels});

    final vm = LiveTvGuideViewModel(client);
    await vm.load();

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
    'moving the window replaces loaded rows without a loading state',
    () async {
      when(
        () => liveTv.getChannels(
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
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
      addTearDown(vm.dispose);
      return vm.load().then((_) {
        vm.scheduleBoundaryRefresh();
        // at(-60) is retained by the back-slice and must never be selected.
        expect(vm.boundaryDueAt, at(30));
      });
    });

    test(
      'a cached future start promotes without a future-guide reload',
      () async {
        items = [_span('upcoming', 'c0', at(30), at(60))];
        final vm = LiveTvGuideViewModel(client, now: () => clock);
        addTearDown(vm.dispose);
        await vm.load(windowStart: at(0), livePosition: false);
        expect(requestedFrom, [at(0)]);

        vm.scheduleBoundaryRefresh();
        expect(vm.boundaryDueAt, at(30));

        clock = at(31);
        await vm.handleBoundaryElapsed();

        expect(guideCalls, 1);
        expect(vm.boundaryDueAt, at(60));
      },
    );

    test('an elapsed boundary refreshes exactly once, not in a loop', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      addTearDown(vm.dispose);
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
    });

    test('no newer coverage arms the retry delay', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      addTearDown(vm.dispose);
      await vm.load();
      vm.scheduleBoundaryRefresh();

      clock = at(31);
      await vm.handleBoundaryElapsed();

      expect(
        vm.boundaryDueAt,
        at(31).add(LiveTvGuideViewModel.noNewCoverageRetry),
      );
    });

    test('a cached next program promotes with no request', () async {
      items = [
        _span('ended', 'c0', at(-90), at(-60)),
        _span('airing', 'c0', at(-60), at(30)),
        _span('next', 'c0', at(30), at(90)),
      ];
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      addTearDown(vm.dispose);
      await vm.load();
      vm.scheduleBoundaryRefresh();
      expect(guideCalls, 1);

      clock = at(31);
      await vm.handleBoundaryElapsed();

      expect(guideCalls, 1);
      expect(vm.boundaryDueAt, at(90));
    });

    test(
      'boundary refresh preserves the viewport and covers live horizon',
      () async {
        seedLapsingSchedule();
        final vm = LiveTvGuideViewModel(client, now: () => clock);
        addTearDown(vm.dispose);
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
        when(
          () => liveTv.getChannels(
            sortBy: any(named: 'sortBy'),
            sortOrder: any(named: 'sortOrder'),
            fields: any(named: 'fields'),
            enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
            userId: any(named: 'userId'),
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
        addTearDown(vm.dispose);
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
      },
    );

    test('overlapping rolling refresh calls share one request', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      addTearDown(vm.dispose);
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
    });

    test('a superseding replacement rejects a stale rolling reply', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      addTearDown(vm.dispose);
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

    test('a failed rolling refresh preserves the existing cache', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      addTearDown(vm.dispose);
      await vm.load();

      guideThrows = true;
      await vm.refreshCarouselPrograms();

      expect(vm.programsForChannel('c0').map((p) => p.id), ['ended', 'airing']);
      expect(vm.boundaryDueAt, clock.add(LiveTvGuideViewModel.failureBackoff));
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
      addTearDown(vm.dispose);
      await vm.load();
      vm.scheduleBoundaryRefresh();

      clock = at(31);
      guideThrows = true;
      await vm.handleBoundaryElapsed();

      expect(vm.programsForChannel('c0').map((p) => p.id), ['ended', 'airing']);
      expect(vm.boundaryDueAt, at(31).add(LiveTvGuideViewModel.failureBackoff));
    });

    test('a boundary passed while suspended refreshes on resume', () async {
      seedLapsingSchedule();
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      addTearDown(vm.dispose);
      await vm.load();
      vm.scheduleBoundaryRefresh();

      // The timer couldn't fire while the app was suspended.
      clock = at(45);
      vm.scheduleBoundaryRefresh();
      await pumpEventQueue();

      expect(guideCalls, 2);
    });

    test('an empty schedule arms no timer', () async {
      items = <Map<String, dynamic>>[];
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      addTearDown(vm.dispose);
      await vm.load();
      vm.scheduleBoundaryRefresh();

      expect(vm.boundaryDueAt, isNull);
      expect(guideCalls, 1);
    });

    test('an all-expired schedule refreshes immediately once', () async {
      items = [_span('expired', 'c0', at(-90), at(-30))];
      final vm = LiveTvGuideViewModel(client, now: () => clock);
      addTearDown(vm.dispose);
      await vm.load();

      vm.scheduleBoundaryRefresh();
      await pumpEventQueue();

      expect(guideCalls, 2);
      expect(
        vm.boundaryDueAt,
        clock.add(LiveTvGuideViewModel.noNewCoverageRetry),
      );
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

  for (final synced in [false, true]) {
    test('a favorite reorder does not skip active group search rows (synced: $synced)', () async {
      final api = _GroupedLiveTvApi();
      when(() => client.liveTvApi).thenReturn(api);
      when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => ChannelGroupLineup(
          {for (var i = 0; i < 120; i++) 'c$i': {'Local'}},
          channels: [
            for (var i = 0; i < 120; i++)
              {
                ..._channel('c$i', number: '$i'),
                if (i >= 60) 'Name': 'Late station $i',
              },
          ],
        ),
      );
      final library = _MockUserLibraryApi();
      when(() => client.userLibraryApi).thenReturn(library);
      when(() => library.markFavorite('c119')).thenAnswer((_) async {});
      final firstSearch = Completer<Map<String, dynamic>>();
      var searchStarted = false;
      when(() => _guide(api)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        if (!searchStarted && ids.contains('c60')) {
          searchStarted = true;
          return firstSearch.future;
        }
        return {'Items': [for (final id in ids) _program('p-$id', id)]};
      });
      final vm = LiveTvGuideViewModel(
        client,
        includeChannelGroups: true,
        initialFilter: (GuideFilter.all, 'Local'),
        initialSortBy: ChannelSortBy.favoritesFirst,
      );
      addTearDown(vm.dispose);
      await vm.load();
      vm.setChannelQuery('Late station');
      await pumpEventQueue();
      expect(searchStarted, isTrue);

      if (synced) {
        userDataSync.publish('c119', {'IsFavorite': true});
        vm.syncChannelUserData();
      } else {
        await vm.toggleChannelFavorite('c119');
      }
      expect(vm.filteredChannels.first.id, 'c119');
      firstSearch.complete({
        'Items': [for (var i = 60; i < 110; i++) _program('p-c$i', 'c$i')],
      });
      await pumpEventQueue();
      await vm.loadMorePrograms();

      expect(vm.hasProgramsFor('c119'), isTrue);
      expect(vm.programsForChannel('c119').single.id, 'p-c119');
    });
  }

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
    test(
      'opening a category guide loads the playing channel beyond the first page',
      () async {
        final ids = List.generate(201, (i) => 'c${i.toString().padLeft(3, '0')}');
        _stubChannels(liveTv, ids.map((id) => _channel(id)).toList());
        when(() => _guide(liveTv, category: GuideFilter.sports))
            .thenAnswer(_serverFiltered((_) => true));
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        await vm.load(currentChannelId: 'c200');

        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.last.id, 'c200');
        expect(vm.programsForChannel('c200').single.id, 'p-c200');
      },
    );

    test(
      'a category search ignores an old window and repeats on a date change',
      () async {
        _stubChannels(liveTv, [
          for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
        ]);
        final oldSearch = Completer<Map<String, dynamic>>();
        final first = DateTime(2026, 9, 11, 10);
        final next = first.add(const Duration(hours: 1));
        final date = next.add(const Duration(days: 1));
        var oldSearchStarted = false;
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
          (invocation) async {
            final ids = _requestedIds(invocation);
            final start = invocation.namedArguments[#startDate] as DateTime;
            if (ids.length == 1 && ids.single == 'c200') {
              if (start == first) {
                oldSearchStarted = true;
                return oldSearch.future;
              }
              return {
                'Items': [_program('target-${start.day}', 'c200', start: start, isSports: true)],
              };
            }
            return {
              'Items': [for (final id in ids) _program('p-$id', id, start: start, isSports: true)],
            };
          },
        );
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        await vm.load(windowStart: first);
        vm.setChannelQuery('Ch c200');
        await pumpEventQueue();
        expect(oldSearchStarted, isTrue);
        await vm.setWindowStart(next);
        oldSearch.complete({
          'Items': [_program('old', 'c200', start: first, isSports: true)],
        });
        await pumpEventQueue();
        expect(vm.programsForChannel('c200').single.id, 'target-11');

        await vm.setDate(date);
        expect(vm.filteredChannels.single.id, 'c200');
        expect(vm.programsForChannel('c200').single.id, 'target-12');
      },
    );

    test('search recovers when the selected Sports category page fails', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final browse = Completer<Map<String, dynamic>>();
      final requests = <List<String>>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        requests.add(ids);
        if (ids.length > 1) return browse.future;
        return {
          'Items': [_program('target', 'c200', isSports: true)],
        };
      });
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      await vm.load();
      vm.setFilter(GuideFilter.sports);
      await pumpEventQueue();
      expect(requests.single, isNot(contains('c200')));

      vm.setChannelQuery('Ch c200');
      browse.completeError(TimeoutException('initial Sports browse page'));
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(requests.skip(1), [['c200']]);
      expect(vm.filteredChannels.single.id, 'c200');
      expect(vm.programsForChannel('c200').single.id, 'target');
    });

    test('clearing a pending Sports search resumes an interrupted browse', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final firstPage = Completer<Map<String, dynamic>>();
      final search = Completer<Map<String, dynamic>>();
      var browseRequests = 0;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        if (ids.length == 1 && ids.single == 'c200') return search.future;
        if (++browseRequests == 1) return firstPage.future;
        return {
          'Items': [
            for (final id in ids) _program('browse-$id', id, isSports: true),
          ],
        };
      });
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      await vm.load();
      vm.setFilter(GuideFilter.sports);
      vm.setChannelQuery('Ch c200');
      firstPage.completeError(TimeoutException('initial Sports page'));
      await pumpEventQueue();
      expect(vm.state, GuideState.loading);
      expect(browseRequests, 1);

      vm.setChannelQuery('');
      search.complete({
        'Items': [_program('search-result', 'c200', isSports: true)],
      });
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(browseRequests, 2);
      expect(vm.filteredChannels.first.id, 'c0');
      expect(vm.programsForChannel('c0').single.id, 'browse-c0');
    });

    test('category search refreshes retained reads after moving the window in All Channels', () async {
      _stubChannels(liveTv, [_channel('c0'), _channel('c1')]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(hours: 2));
      final categoryWindows = <DateTime>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
        final window = call.namedArguments[#startDate] as DateTime;
        categoryWindows.add(window);
        final id = window == first ? 'c0' : 'c1';
        return {'Items': [_program('sports-$id', id, start: window, isSports: true)]};
      });
      final vm = LiveTvGuideViewModel(client, initialFilter: (GuideFilter.sports, null));
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      vm.setFilter(GuideFilter.all);
      vm.setFilter(GuideFilter.sports);
      vm.setChannelQuery('Ch c0');
      await pumpEventQueue();
      expect(categoryWindows, [first]);
      expect(vm.filteredChannels.single.id, 'c0');

      vm.setFilter(GuideFilter.all, clearSearch: true);
      await vm.setWindowStart(next);
      vm.setFilter(GuideFilter.sports);
      vm.setChannelQuery('Ch c0');
      await pumpEventQueue();

      expect(categoryWindows, [first, next]);
      expect(vm.filteredChannels, isEmpty);
      expect(vm.surfingChannels.single.id, 'c1');
    });

    test('a failed category search keeps the query for Retry', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      var offline = true;
      final requested = <List<String>>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          requested.add(ids);
          if (!offline && ids.length > 1) {
            throw TimeoutException('unrelated Sports page');
          }
          if (offline && ids.length == 1 && ids.single == 'c200') {
            throw Exception('offline');
          }
          return {'Items': [for (final id in ids) _program('p-$id', id, isSports: true)]};
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load();
      requested.clear();
      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();
      expect(vm.state, GuideState.error);

      offline = false;
      await vm.retry();
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c200');
      expect(requested, [
        ['c200'],
        ['c200'],
      ]);
      expect(vm.programsForChannel('c200').single.id, 'p-c200');
    });

    test('category search Retry recovers the matching station after a new page fails', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      var pageUnavailable = true;
      final newReads = <List<String>>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          final window = invocation.namedArguments[#startDate] as DateTime;
          final isTarget = ids.length == 1 && ids.single == 'c200';
          if (window == first && isTarget) {
            throw TimeoutException('old search');
          }
          if (window == next) {
            newReads.add(ids);
            if (pageUnavailable && !isTarget) {
              throw TimeoutException('unrelated page');
            }
          }
          return {
            'Items': [
              if (isTarget) _program('target', 'c200', start: window, isSports: true),
              if (ids.contains('c0'))
                _program('page', 'c0', start: window, isSports: true),
              for (final id in ids)
                if (id != 'c0' && id != 'c200')
                  _program('p-$id', id, start: window, isSports: true),
            ],
          };
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();
      expect(vm.state, GuideState.error);

      await vm.retry(windowStart: next);
      expect(vm.state, GuideState.ready);
      expect(vm.windowStart, next);
      expect(vm.filteredChannels.single.id, 'c200');
      expect(vm.surfingChannels.single.id, 'c200');
      expect(vm.programsForChannel('c200').single.startDate, next);
      expect(newReads.first, contains('c0'));
      expect(newReads.where((ids) => ids.contains('c200')), [
        ['c200'],
      ]);

      pageUnavailable = false;
      vm.setFilter(GuideFilter.sports, clearSearch: true);
      await pumpEventQueue();
      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c0').single.startDate, next);
      expect(vm.programsForChannel('c200').single.startDate, next);
    });

    test('a date change keeps category search usable when its ordinary page fails', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(days: 1));
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          final window = invocation.namedArguments[#startDate] as DateTime;
          if (window == next && ids.length > 1) {
            throw TimeoutException('ordinary Sports page');
          }
          return {
            'Items': [
              for (final id in ids)
                _program('sports-$id', id, start: window, isSports: true),
            ],
          };
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();

      await vm.setDate(next);

      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c200');
      expect(vm.programsForChannel('c200').single.startDate, next);
    });

    test('Sports search stays usable while the off-page playing station fails', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 220; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      final playingPage = Completer<Map<String, dynamic>>();
      var lookupStarted = false;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          final start = invocation.namedArguments[#startDate] as DateTime;
          if (start == next && ids.length == 1 && ids.single == 'c220') {
            lookupStarted = true;
            return playingPage.future;
          }
          return {
            'Items': [
              for (final id in ids)
                _program('sports-$id', id, start: start, isSports: true),
            ],
          };
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first, currentChannelId: 'c220');
      vm.setChannelQuery('Ch c0');
      await pumpEventQueue();

      final moving = vm.setWindowStart(next, currentChannelId: 'c220');
      await pumpEventQueue();
      final stateDuringLookup = vm.state;
      final resultsDuringLookup = vm.filteredChannels.map((c) => c.id).toList();
      playingPage.completeError(TimeoutException('playing station'));
      await moving;
      await pumpEventQueue();

      expect(lookupStarted, isTrue);
      expect(stateDuringLookup, GuideState.ready);
      expect(resultsDuringLookup, ['c0']);
      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c0').single.startDate, next);
    });

    for (final firstPageHasMatch in [false, true]) {
      test('clearing a partial category search resumes from the saved cursor (earlier match: $firstPageHasMatch)', () async {
        _stubChannels(liveTv, [
          for (var i = 0; i <= 400; i++) _channel('c$i', number: '$i'),
        ]);
        final first = DateTime(2026, 9, 11, 10);
        final next = first.add(const Duration(days: 1));
        var pageUnavailable = true;
        final ordinaryPages = <String>[];
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
          (invocation) async {
            final ids = _requestedIds(invocation);
            final window = invocation.namedArguments[#startDate] as DateTime;
            if (window == first && ids.length == 1 && ids.single == 'c400') {
              throw TimeoutException('first search');
            }
            if (window == next && ids.length > 1) {
              ordinaryPages.add(ids.first);
              if (pageUnavailable && ids.first == 'c200') {
                throw TimeoutException('second Sports page');
              }
            }
            return {
              'Items': [
                for (final id in ids)
                  if ((window == first && id != 'c400') ||
                      (window == next && (id == 'c200' || (firstPageHasMatch && id == 'c0'))))
                    _program('sports-$id', id, start: window, isSports: true),
              ],
            };
          },
        );
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        await vm.load(windowStart: first);
        vm.setChannelQuery('Ch c400');
        await pumpEventQueue();
        expect(vm.state, GuideState.error);
        await vm.retry(windowStart: next);
        expect(vm.filteredChannels, isEmpty);
        expect(ordinaryPages, ['c0', 'c200']);

        pageUnavailable = false;
        vm.setChannelQuery('');
        await pumpEventQueue();

        expect(ordinaryPages, ['c0', 'c200', 'c200']);
        expect(vm.filteredChannels.map((channel) => channel.id), [if (firstPageHasMatch) 'c0', 'c200']);
      });
    }

    test('leaving a stale category search lets All Channels load after an old failure', () async {
      _stubChannels(liveTv, [_channel('c0')]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      final oldPage = Completer<Map<String, dynamic>>();
      final sports = _serverFiltered((_) => true);
      when(() => _guide(liveTv)).thenAnswer((invocation) async => {
        'Items': [
          if (invocation.namedArguments[#startDate] == next)
            _program('new-all-listing', 'c0', start: next),
        ],
      });
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) => invocation.namedArguments[#startDate] == next
            ? oldPage.future
            : sports(invocation),
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first, currentChannelId: 'c0');
      await vm.setWindowStart(next, currentChannelId: 'c0');
      vm.setChannelQuery('Ch c0', currentChannelId: 'c0');
      await pumpEventQueue();
      expect(vm.state, GuideState.loading);

      vm.setFilter(GuideFilter.all, clearSearch: true);
      oldPage.completeError(TimeoutException('obsolete Sports search'));
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c0').single.id, 'new-all-listing');
    });

    test('search after a Sports window move reloads the playing station', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 201; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final window = invocation.namedArguments[#startDate] as DateTime;
          return {
            'Items': [
              for (final id in _requestedIds(invocation))
                _program('sports-$id', id, start: window, isSports: true),
            ],
          };
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first, currentChannelId: 'c200');
      expect(vm.programsForChannel('c200').single.startDate, first);

      await vm.setWindowStart(next, currentChannelId: 'c200');
      vm.setChannelQuery('Ch c201', currentChannelId: 'c200');
      await pumpEventQueue();

      expect(vm.filteredChannels.single.id, 'c201');
      expect(vm.surfingChannels.map((channel) => channel.id), contains('c200'));
      expect(vm.programsForChannel('c200').single.startDate, next);
    });

    test('a search retry uses the new Sports lineup for surfing', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (call) async {
          final ids = _requestedIds(call);
          final window = call.namedArguments[#startDate] as DateTime;
          if (window == first && ids.contains('c200')) {
            throw TimeoutException('old search request');
          }
          return {
            'Items': [
              for (final id in ids)
                _program('sports-$id', id, start: window, isSports: true),
            ],
          };
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();
      expect(vm.state, GuideState.error);

      await vm.retry(windowStart: next);
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c200');
      expect(vm.surfingChannels.map((channel) => channel.id), containsAll(['c0', 'c200']));
      expect(vm.programsForChannel('c0').single.startDate, next);
      expect(vm.programsForChannel('c200').single.startDate, next);
    });
    test('a category reload fetches a search typed during its previous lookup', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 201; i++) _channel('c$i', number: '$i'),
      ]);
      final oldSearch = Completer<Map<String, dynamic>>();
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(days: 1));
      var oldSearchStarted = false;
      final answer = _serverFiltered((_) => true);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          if (invocation.namedArguments[#startDate] == next &&
              ids.length == 1 &&
              ids.single == 'c200') {
            oldSearchStarted = true;
            return oldSearch.future;
          }
          if (ids.length == 1 && ids.single == 'c201') {
            return {
              'Items': [
                if (invocation.namedArguments[#startDate] == next)
                  _program('new-date', 'c201', start: next, isSports: true),
              ],
            };
          }
          return answer(invocation);
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();

      final reload = vm.setDate(next);
      await pumpEventQueue();
      expect(oldSearchStarted, isTrue);
      vm.setChannelQuery('Ch c201');
      oldSearch.complete({'Items': <dynamic>[]});
      await reload;
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c201');
      expect(vm.programsForChannel('c201').single.startDate, next);
    });

    test('an earlier category search cannot overwrite the current query', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final oldSearch = Completer<Map<String, dynamic>>();
      final answer = _serverFiltered((_) => true);
      var lookups = 0;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          if (ids.length == 1 && ids.single == 'c200' && lookups++ == 0) {
            return oldSearch.future;
          }
          return answer(invocation);
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load();
      vm.setChannelQuery('200');
      await pumpEventQueue();
      expect(lookups, 1);
      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();
      oldSearch.complete({
        'Items': [_program('old', 'c200', isSports: true)],
      });
      await pumpEventQueue();
      expect(vm.programsForChannel('c200').single.id, 'p-c200');
    });

    test(
      'older paging must not replace active category search listings',
      () async {
        _stubChannels(liveTv, [
          for (var i = 0; i <= 400; i++) _channel('c$i', number: '$i'),
        ]);
        final olderPage = Completer<Map<String, dynamic>>();
        final answer = _serverFiltered((_) => true);
        var olderPageStarted = false;
        var targetedLookupStarted = false;
        when(() => _guide(liveTv, category: GuideFilter.sports))
            .thenAnswer((invocation) async {
              final ids = _requestedIds(invocation);
              if (ids.length > 1 && ids.first == 'c200') {
                olderPageStarted = true;
                return olderPage.future;
              }
              if (ids.length == 1 && ids.single == 'c200') {
                targetedLookupStarted = true;
                return {
                  'Items': [_program('newer-result', 'c200', isSports: true)],
                };
              }
              return answer(invocation);
            });
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        await vm.load();
        final scroll = vm.loadMorePrograms();
        await pumpEventQueue();
        expect(olderPageStarted, isTrue);
        vm.setChannelQuery('Ch c200');
        await pumpEventQueue();
        expect(targetedLookupStarted, isTrue);
        expect(vm.filteredChannels.single.id, 'c200');
        expect(vm.programsForChannel('c200').single.id, 'newer-result');
        olderPage.complete({
          'Items': [_program('older-result', 'c200', isSports: true)],
        });
        await scroll;
        expect(vm.programsForChannel('c200').single.id, 'newer-result');
      },
    );

    test('a failed Sports browse page does not restart behind Search', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 400; i++) _channel('c$i', number: '$i'),
      ]);
      final pendingPage = Completer<Map<String, dynamic>>();
      final listings = _serverFiltered((_) => true);
      final browsePages = <String>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
        final ids = _requestedIds(call);
        if (ids.length == 1 && ids.single == 'c200') {
          return {'Items': [_program('target', 'c200', isSports: true)]};
        }
        browsePages.add(ids.first);
        if (ids.first == 'c200') return pendingPage.future;
        return listings(call);
      });
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load();
      final page = vm.loadMorePrograms();
      expect(browsePages, ['c0', 'c200']);

      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();
      expect(vm.filteredChannels.single.id, 'c200');

      pendingPage.completeError(TimeoutException('superseded Sports browse page'));
      await page;
      await pumpEventQueue();
      expect(browsePages, ['c0', 'c200']);
      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c200').single.id, 'target');

      vm.setChannelQuery('');
      await vm.loadMorePrograms();
      expect(browsePages, ['c0', 'c200', 'c201']);
      expect(vm.filteredChannels.map((channel) => channel.id), contains('c201'));
    });

    for (final anotherMatch in [false, true]) {
      test('background category results can clear a Search error (unread match: $anotherMatch)', () async {
        _stubChannels(liveTv, [
          for (var i = 0; i <= 201; i++) _channel('c$i', number: '$i'),
        ]);
        final background = Completer<Map<String, dynamic>>();
        final search = Completer<Map<String, dynamic>>();
        final listings = _serverFiltered((_) => true);
        var targetedReads = 0;
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
          if (_requestedIds(call).first == 'c200') {
            return ++targetedReads == 1 ? background.future : search.future;
          }
          return listings(call);
        });
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        await vm.load();
        final lookup = vm.ensureCategoryChannel('c200');

        vm.setChannelQuery(anotherMatch ? 'Ch c20' : 'Ch c200');
        await pumpEventQueue();
        expect(targetedReads, 2);
        search.completeError(TimeoutException('Sports Search'));
        await pumpEventQueue();
        expect(vm.state, GuideState.error);

        background.complete({
          'Items': [_program('match', 'c200', isSports: true)],
        });
        await lookup;

        expect(vm.programsForChannel('c200').single.id, 'match');
        expect(vm.state, anotherMatch ? GuideState.error : GuideState.ready);
      });
    }

    Future<void> checkRecordingRefresh({required bool stationStillMatches}) async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 400; i++) _channel('c$i', number: '$i'),
      ]);
      final oldSearch = Completer<Map<String, dynamic>>();
      final listings = _serverFiltered((_) => true);
      var searchStarted = false;
      var recordingRefreshed = false;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (call) async {
          final ids = _requestedIds(call);
          if (ids.length == 1 && ids.single == 'c200') {
            searchStarted = true;
            return oldSearch.future;
          }
          if (recordingRefreshed) {
            return {
              'Items': [
                for (final id in ids)
                  if (stationStillMatches || id != 'c200')
                    {
                      ..._program('p-$id', id, isSports: true),
                      if (id == 'c200') 'TimerId': 'recording',
                    },
              ],
            };
          }
          return listings(call);
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load();
      final page = vm.loadMorePrograms();
      vm.setChannelQuery('Ch c200');
      await page;
      expect(searchStarted, isTrue);
      recordingRefreshed = true;
      await vm.recordingChanged();
      if (stationStillMatches) {
        expect(vm.programsForChannel('c200').single.hasTimer, isTrue);
      } else {
        expect(vm.filteredChannels, isEmpty);
      }

      oldSearch.complete({
        'Items': [_program('p-c200', 'c200', isSports: true)],
      });
      await pumpEventQueue();
      if (stationStillMatches) {
        expect(vm.programsForChannel('c200').single.hasTimer, isTrue);
      } else {
        expect(vm.filteredChannels, isEmpty);
        expect(vm.surfingChannels.any((channel) => channel.id == 'c200'), isFalse);
      }
    }

    test('a recording refresh clears a stale match before Search', () async {
      _stubChannels(liveTv, [_channel('c1'), _channel('c2')]);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        _serverFiltered((_) => true),
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load();
      expect(vm.filteredChannels.map((channel) => channel.id), ['c1', 'c2']);

      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        _serverFiltered((id) => id == 'c2'),
      );
      await vm.recordingChanged();
      vm.setChannelQuery('Ch c1');
      await pumpEventQueue();

      expect(vm.filteredChannels, isEmpty);
      expect(vm.surfingChannels.map((channel) => channel.id), ['c2']);
    });

    test(
      'a recording refresh outlasts an older category search',
      () => checkRecordingRefresh(stationStillMatches: true),
    );
    test(
      'a recording refresh removes an earlier category match before a pending search returns',
      () => checkRecordingRefresh(stationStillMatches: false),
    );


    for (final lookupFails in [false, true]) {
      test(
        'a category page outlasts an older targeted lookup (fails: $lookupFails)',
        () async {
          _stubChannels(liveTv, [
            for (var i = 0; i <= 400; i++) _channel('c$i', number: '$i'),
          ]);
          final oldSearch = Completer<Map<String, dynamic>>();
          final answer = _serverFiltered((_) => true);
          var started = false;
          when(() => _guide(liveTv, category: GuideFilter.sports))
              .thenAnswer((invocation) async {
                final ids = _requestedIds(invocation);
                if (ids.length == 1 && ids.single == 'c200') {
                  started = true;
                  return oldSearch.future;
                }
                return answer(invocation);
              });
          final vm = LiveTvGuideViewModel(
            client,
            initialFilter: (GuideFilter.sports, null),
          );
          addTearDown(vm.dispose);
          await vm.load();
          vm.setChannelQuery('Ch c200');
          await pumpEventQueue();
          expect(started, isTrue);

          await vm.loadMorePrograms();
          expect(vm.programsForChannel('c200').single.id, 'p-c200');
          if (lookupFails) {
            oldSearch.completeError(
              Exception('obsolete targeted lookup offline'),
            );
          } else {
            oldSearch.complete({
              'Items': [_program('older-target', 'c200', isSports: true)],
            });
          }
          await pumpEventQueue();
          expect(vm.state, GuideState.ready);
          expect(vm.programsForChannel('c200').single.id, 'p-c200');
        },
      );
    }

    test('a pending Sports page clears a resolved category search error', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 400; i++) _channel('c$i', number: '$i'),
      ]);
      final pendingPage = Completer<Map<String, dynamic>>();
      final listings = _serverFiltered((_) => true);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (call) async {
          final ids = _requestedIds(call);
          if (!ids.contains('c200')) return listings(call);
          if (ids.length == 1) throw TimeoutException('targeted search');
          return pendingPage.future;
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load();
      final page = vm.loadMorePrograms();
      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();
      expect(vm.state, GuideState.error);

      pendingPage.complete({
        'Items': [_program('resolved-result', 'c200', isSports: true)],
      });
      await page;
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c200');
      expect(vm.programsForChannel('c200').single.id, 'resolved-result');
    });

    test('sorting restarts the active category search', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 500; i++) _channel('c$i', number: '$i'),
      ]);
      final oldSearch = Completer<Map<String, dynamic>>();
      final answer = _serverFiltered((_) => true);
      var lookups = 0;
      var browsePages = 0;
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          if (ids.length > 1) browsePages++;
          if (ids.length == 1 && ids.single == 'c500' && lookups++ == 0) {
            return oldSearch.future;
          }
          return answer(invocation);
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load();
      expect(browsePages, 1);
      vm.setChannelQuery('Ch c500');
      await pumpEventQueue();
      vm.setSortBy(ChannelSortBy.favoritesFirst);
      await pumpEventQueue();
      oldSearch.complete({'Items': <dynamic>[]});
      await pumpEventQueue();
      expect(vm.filteredChannels.single.id, 'c500');
      expect(vm.programsForChannel('c500').single.id, 'p-c500');
      expect(lookups, 2);
      expect(browsePages, 1);

      vm.setChannelQuery('');
      await pumpEventQueue();
      expect(browsePages, 2);
    });

    test(
      'sorting a search during category activation finishes opening it',
      () async {
        _stubChannels(liveTv, [
          for (var i = 0; i <= 500; i++) _channel('c$i', number: '$i'),
        ]);
        final firstPage = Completer<Map<String, dynamic>>();
        final oldSearch = Completer<Map<String, dynamic>>();
        final answer = _serverFiltered((_) => true);
        var firstRequest = true;
        var lookups = 0;
        when(() => _guide(liveTv, category: GuideFilter.sports))
            .thenAnswer((invocation) async {
              if (firstRequest) {
                firstRequest = false;
                return firstPage.future;
              }
              final ids = _requestedIds(invocation);
              if (ids.length == 1 && ids.single == 'c500' && lookups++ == 0) {
                return oldSearch.future;
              }
              return answer(invocation);
            });
        final vm = LiveTvGuideViewModel(client);
        addTearDown(vm.dispose);
        await vm.load();
        vm.setFilter(GuideFilter.sports);
        vm.setChannelQuery('Ch c500');
        firstPage.complete({
          'Items': [
            for (var i = 0; i < 60; i++)
              _program('p-c$i', 'c$i', isSports: true),
          ],
        });
        await pumpEventQueue();
        expect(vm.state, GuideState.loading);
        expect(lookups, 1);

        vm.setSortBy(ChannelSortBy.name);
        await pumpEventQueue();
        oldSearch.complete({
          'Items': [_program('stale', 'c500', isSports: true)],
        });
        await pumpEventQueue();

        expect(vm.state, GuideState.ready);
        expect(vm.filteredChannels.single.id, 'c500');
        expect(vm.programsForChannel('c500').single.id, 'p-c500');
      },
    );

    test('sorting after clearing a pending category search finishes activation', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final firstPage = Completer<Map<String, dynamic>>();
      final targeted = Completer<Map<String, dynamic>>();
      var reads = 0;
      var targetedStarted = false;
      final answer = _serverFiltered((_) => true);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) {
        if (++reads == 1) return firstPage.future;
        if (_requestedIds(call).length == 1 &&
            _requestedIds(call).single == 'c200' &&
            !targetedStarted) {
          targetedStarted = true;
          return targeted.future;
        }
        return answer(call);
      });
      final vm = LiveTvGuideViewModel(client);
      addTearDown(vm.dispose);
      await vm.load();
      vm.setFilter(GuideFilter.sports);
      vm.setChannelQuery('Ch c200');
      firstPage.complete({
        'Items': [
          for (var i = 0; i < 24; i++) _program('sports-$i', 'c$i', isSports: true),
        ],
      });
      await pumpEventQueue();
      expect(targetedStarted, isTrue);
      expect(vm.state, GuideState.loading);

      vm.setChannelQuery('');
      vm.setSortBy(ChannelSortBy.name);
      targeted.completeError(TimeoutException('cleared search'));
      await pumpEventQueue();

      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.length, greaterThanOrEqualTo(24));
    });

    test('a live category search refresh rechecks the playing station', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      final playingWindows = <DateTime>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (call) async {
          final ids = _requestedIds(call);
          final window = call.namedArguments[#startDate] as DateTime;
          if (ids.contains('c200')) playingWindows.add(window);
          return {
            'Items': [
              for (final id in ids)
                _program('sport-$id', id, start: window, isSports: true),
            ],
          };
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first, currentChannelId: 'c200');
      vm.setChannelQuery('Ch c17');
      await pumpEventQueue();

      await vm.setWindowStart(
        next,
        livePosition: true,
        currentChannelId: 'c200',
      );
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.any((channel) => channel.id == 'c200'), isFalse);
      expect(vm.surfingChannels.last.id, 'c200');
      expect(playingWindows, [first, next]);
      expect(vm.programsForChannel('c200').single.startDate, next);
    });
    for (final stillMatches in [false, true]) {
      test('a Sports date reload checks the playing station (matches: $stillMatches)', () async {
        _stubChannels(liveTv, [
          for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
        ]);
        final first = DateTime(2026, 9, 11, 10);
        final next = first.add(const Duration(days: 1));
        final stationReads = <DateTime>[];
        when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
          final ids = _requestedIds(call);
          final window = call.namedArguments[#startDate] as DateTime;
          if (ids.contains('c200')) stationReads.add(window);
          return {
            'Items': [
              for (final id in ids)
                if (id != 'c200' || window == first || stillMatches)
                  _program('sports-$id', id, start: window, isSports: true),
            ],
          };
        });
        final vm = LiveTvGuideViewModel(
          client,
          initialFilter: (GuideFilter.sports, null),
        );
        addTearDown(vm.dispose);
        await vm.load(windowStart: first, currentChannelId: 'c200');
        expect(vm.surfingChannels.last.id, 'c200');

        await vm.setDate(next, currentChannelId: 'c200');
        expect(vm.state, GuideState.ready);
        expect(stationReads, [first, next]);
        if (stillMatches) {
          expect(vm.programsForChannel('c200').single.startDate, next);
        } else {
          expect(vm.programsForChannel('c200'), isEmpty);
          expect(vm.surfingChannels.any((channel) => channel.id == 'c200'), isFalse);
        }
      });
    }

    test('a window move during Sports opening can recover through Search', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(minutes: 30));
      final opening = Completer<Map<String, dynamic>>();
      final reads = <List<String>>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) async {
        final start = call.namedArguments[#startDate] as DateTime;
        final ids = _requestedIds(call);
        if (start == first) return opening.future;
        reads.add(ids);
        if (ids.length != 1 || ids.single != 'c200') {
          throw TimeoutException('replacement Sports browse');
        }
        return {
          'Items': [_program('target', 'c200', start: next, isSports: true)],
        };
      });
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      final load = vm.load(windowStart: first);
      await pumpEventQueue();
      await vm.setWindowStart(next);
      vm.setChannelQuery('Ch c200');
      opening.complete({
        'Items': [
          for (var i = 0; i < 24; i++)
            _program('old-$i', 'c$i', start: first, isSports: true),
        ],
      });
      await load;

      expect(reads, hasLength(2));
      expect(reads.last, ['c200']);
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c200');
    });

    test('a resized Sports search can hand off to plain All Channels', () async {
      _stubChannels(liveTv, [_channel('c0')]);
      final first = DateTime(2026, 9, 11, 10);
      final oldPage = Completer<Map<String, dynamic>>();
      final sports = _serverFiltered((_) => true);
      var resizing = false;
      var resizedPageStarted = false;
      when(() => _guide(liveTv)).thenAnswer((invocation) async {
        final end = invocation.namedArguments[#endDate];
        return {
          'Items': [
            _program(
              end == first.add(const Duration(hours: 7)) ? 'resized' : 'ordinary',
              'c0',
              start: first,
            ),
          ],
        };
      });
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer((call) {
        if (resizing) {
          resizedPageStarted = true;
          return oldPage.future;
        }
        return sports(call);
      });
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      vm.setChannelQuery('Ch c0');
      await pumpEventQueue();
      resizing = true;

      final reload = vm.setWindow(const Duration(hours: 7));
      await pumpEventQueue();
      expect(resizedPageStarted, isTrue);
      vm.setFilter(GuideFilter.all, clearSearch: true);
      oldPage.completeError(TimeoutException('obsolete Sports resize'));
      await reload;

      expect(vm.state, GuideState.ready);
      expect(vm.programsForChannel('c0').single.id, 'resized');
    });
    test('a new category search fetches matches for the new window', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 200; i++) _channel('c$i', number: '$i'),
      ]);
      final first = DateTime(2026, 9, 11, 10);
      final next = first.add(const Duration(hours: 1));
      final answer = _serverFiltered((_) => true);
      final targetedWindows = <DateTime>[];
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          if (ids.length == 1 && ids.single == 'c200') {
            final start = invocation.namedArguments[#startDate] as DateTime;
            targetedWindows.add(start);
            if (start == first) return {'Items': <dynamic>[]};
            return {
              'Items': [_program('next-window', 'c200', start: next, isSports: true)],
            };
          }
          return answer(invocation);
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load(windowStart: first);
      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();
      expect(vm.filteredChannels, isEmpty);

      vm.setChannelQuery('');
      await vm.setWindowStart(next);
      vm.setChannelQuery('Ch c200');
      await pumpEventQueue();
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c200');
      expect(targetedWindows, [first, next]);
      expect(vm.programsForChannel('c200').single.startDate, next);
    });

    test('sorting clears a previous error when the category search succeeds', () async {
      _stubChannels(liveTv, [
        for (var i = 0; i <= 500; i++) _channel('c$i', number: '$i'),
      ]);
      var offline = true;
      final answer = _serverFiltered((_) => true);
      when(() => _guide(liveTv, category: GuideFilter.sports)).thenAnswer(
        (invocation) async {
          final ids = _requestedIds(invocation);
          if (offline && ids.length == 1 && ids.single == 'c500') {
            throw Exception('offline');
          }
          return answer(invocation);
        },
      );
      final vm = LiveTvGuideViewModel(
        client,
        initialFilter: (GuideFilter.sports, null),
      );
      addTearDown(vm.dispose);
      await vm.load();
      vm.setChannelQuery('Ch c500');
      await pumpEventQueue();
      expect(vm.state, GuideState.error);

      offline = false;
      vm.setSortBy(ChannelSortBy.favoritesFirst);
      await pumpEventQueue();
      expect(vm.state, GuideState.ready);
      expect(vm.filteredChannels.single.id, 'c500');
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
