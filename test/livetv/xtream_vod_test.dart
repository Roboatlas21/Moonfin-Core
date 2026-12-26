import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:playback_core/playback_core.dart'
    show PlaybackManager, PlaybackBringupState;
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:moonfin/data/services/user_data_sync.dart';
import 'package:moonfin/data/services/xtream_vod.dart';
import 'package:moonfin/data/viewmodels/live_tv_guide_view_model.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/ui/screens/livetv/guide/guide_filter_picker.dart';
import 'package:moonfin/ui/screens/livetv/guide/vod_browser.dart';
import 'package:moonfin/ui/widgets/media_card.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:server_core/server_core.dart';
import 'package:server_emby/server_emby.dart';
import 'package:server_jellyfin/server_jellyfin.dart';

const _series = (
  kind: VodKind.series,
  shelf: VodShelf.group,
  id: '7',
  name: 'Drama',
);

class _Guide extends Mock implements LiveTvGuideViewModel {}

class _Player extends Mock implements PlaybackManager {}

class _SavedTitle extends VodTitle {
  _SavedTitle(int index, {String kind = 'movie'})
    : super.fromJson({
        'Kind': kind,
        'Id': '$index',
        'ItemId': '$index',
        'Name': 'Movie $index',
      });

  @override
  bool favorite = true;
  @override
  bool played = false;
  @override
  int get ticks => played ? 0 : 100;
}

class _SavedApi extends Mock implements XtreamVod {
  final saved = List.generate(61, _SavedTitle.new, growable: true);
  final episode = _SavedTitle(1, kind: 'episode')..favorite = false;
  final starts = <int>[];
  Completer<void>? pending;

  @override
  bool get active => true;

  @override
  Future<({List<VodTitle> titles, int next, int total})> page(
    VodGroup group, {
    required int start,
    VodTitle? series,
    VodTitle? season,
  }) async {
    if (series != null) {
      final title = season == null ? _SavedTitle(3, kind: 'season') : episode;
      return (titles: [title], next: 1, total: 1);
    }
    starts.add(start);
    if (start > 0 && pending != null) await pending!.future;
    final titles = saved.skip(start).take(60).toList();
    return (titles: titles, next: start + titles.length, total: saved.length);
  }

  @override
  Future<void> toggle(
    VodGroup group,
    VodTitle title, {
    required bool favorite,
  }) async {
    if (favorite && title == episode && !episode.favorite) {
      episode.favorite = true;
      saved.insert(0, episode);
      return;
    }
    final removed = saved.removeAt(saved.indexOf(title as _SavedTitle));
    if (favorite) {
      removed.favorite = false;
    } else {
      removed.played = true;
    }
  }
}

class _Provider extends Interceptor {
  final requests = <RequestOptions>[];
  final pages = <String>[];
  bool resolved = false;
  bool multiple = false;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    requests.add(options);
    final query = options.queryParameters;
    final kind = query['kind'];
    Object reply;
    switch (options.uri.path) {
      case '/Moonfin/Vod/Groups':
        reply = [
          {'Id': '7', 'Name': kind == 'movie' ? 'Film club' : 'Drama'},
        ];
      case '/Moonfin/Vod/Items':
        pages.add(kind as String);
        reply = {
          'TotalRecordCount': multiple && kind == 'series' ? 2 : 1,
          'Items': [
            if (multiple && kind == 'series')
              {'Kind': kind, 'Id': '21', 'Name': 'First series'},
            {
              'Kind': kind,
              'Id': '22',
              'Name': switch (kind) {
                'season' => 'Season 1',
                'episode' => 'Pilot',
                _ => 'New series',
              },
              if (kind != 'series') 'Season': 1,
              if (kind == 'episode') 'Number': 2,
              if (resolved) 'ItemId': 'saved',
            },
          ],
        };
      case '/Moonfin/Vod/Resolve':
        resolved = true;
        reply = {'ItemId': 'saved'};
      case '/Users/viewer/Items':
      case '/Items':
        reply = {
          'Items': [
            {
              'Id': 'saved',
              'Name': 'New series',
              'Type': 'Series',
              'UserData': {'IsFavorite': true},
            },
          ],
        };
      default:
        throw StateError('Unexpected route ${options.uri.path}');
    }
    handler.resolve(
      Response(requestOptions: options, statusCode: 200, data: reply),
    );
  }
}

Widget _app(Widget child) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: Scaffold(body: child),
);

void main() {
  late _Provider server;
  late JellyfinMediaServerClient client;
  late XtreamVod api;

  setUp(() {
    server = _Provider();
    client =
        JellyfinMediaServerClient(
            baseUrl: 'https://server.invalid',
            deviceInfo: const DeviceInfo(
              id: 'a',
              name: 'TV',
              appName: 'Moonfin',
              appVersion: '1',
            ),
            interceptors: [server],
          )
          ..accessToken = 'token'
          ..userId = 'one';
    api = XtreamVod(
      client,
      'home',
      account: 'A',
      http: Dio()..interceptors.add(server),
    );
  });
  tearDown(() {
    api.dispose();
    userDataSync.reset();
    PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic);
  });

  test(
    'Emby reads the signed-in viewer’s saved series with the shared VOD routes',
    () async {
      server.resolved = true;
      final emby =
          EmbyMediaServerClient(
              baseUrl: 'https://emby.invalid',
              deviceInfo: client.deviceInfo,
              interceptors: [server],
            )
            ..accessToken = 'token'
            ..userId = 'viewer';
      final vod = XtreamVod(
        emby,
        'emby',
        account: 'A',
        http: Dio()..interceptors.add(server),
      );
      addTearDown(vod.dispose);
      final page = await vod.page((
        kind: VodKind.series,
        shelf: VodShelf.favorites,
        id: '',
        name: 'Saved',
      ), start: 0);
      expect(server.requests.first.queryParameters['saved'], true);
      expect(server.requests.last.uri.path, '/Users/viewer/Items');
      expect(page.titles.single.favorite, isTrue);
    },
  );

  test(
    'browsing is lazy and resolving uses the batch series favourite state',
    () async {
      expect(await api.groups(VodKind.series), [_series]);
      await api.groups(VodKind.series);
      expect(server.requests, hasLength(1));
      expect(server.requests.single.queryParameters['account'], 'A');
      final page = await api.page(_series, start: 0);
      expect(server.requests.last.queryParameters, {
        'account': 'A',
        'kind': 'series',
        'groupId': '7',
        'start': 0,
        'limit': 60,
      });
      final title = page.titles.single;
      expect(title.itemId, isNull);
      expect(server.resolved, isFalse);
      await api.resolve(_series, title);
      expect(
        server.requests.singleWhere((r) => r.method == 'POST').data['Account'],
        'A',
      );
      expect(title.favorite, isTrue);
      expect(server.requests.last.uri.path, '/Items');
      expect(server.requests.last.queryParameters['Ids'], 'saved');
      expect(server.requests.where((r) => r.method == 'POST'), hasLength(1));
      await api.resolve(_series, title);
      expect(server.requests.where((r) => r.method == 'POST'), hasLength(1));
    },
  );

  test('a session reset or account change invalidates cached groups and pending actions', () async {
    await api.groups(VodKind.series);
    client.userId = 'two';
    await expectLater(api.groups(VodKind.series), throwsStateError);
    client.userId = 'one';
    userDataSync.reset();
    await expectLater(api.page(_series, start: 0), throwsStateError);
    expect(server.requests, hasLength(1));
  });

  testWidgets(
    'picker searches live categories and VOD groups without loading any titles',
    (tester) async {
      PlatformDetection.setInterfaceLayout(InterfaceLayout.phone);
      await tester.binding.setSurfaceSize(const Size(700, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues(const {});
      final store = PreferenceStore();
      await store.init();
      GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
      addTearDown(() => GetIt.instance.reset());
      final guide = _Guide();
      when(() => guide.filterChoice).thenReturn((GuideFilter.all, null));
      when(() => guide.availableGroups).thenReturn(['Local']);
      when(() => guide.availableProgrammeCategories)
          .thenReturn([GuideFilter.sports]);
      when(() => guide.channelCountForGroup('Local')).thenReturn(1);
      await tester.pumpWidget(
        _app(
          GuideFilterPicker(
            vm: guide,
            includeGroups: true,
            includeCategories: () => true,
            sidePanel: false,
            vod: api,
            capabilities: (movies: true, series: true, account: 'A'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final label in [
        'Channel groups',
        'Program categories',
        'VOD movies',
        'VOD series',
      ]) {
        expect(find.text(label), findsOneWidget);
      }
      await tester.enterText(find.byType(EditableText), 'dra');
      await tester.pumpAndSettle();
      expect(find.text('Drama'), findsOneWidget);
      expect(find.text('Film club'), findsNothing);
      expect(server.pages, isEmpty);
    },
  );

  for (final replaced in [false, true]) {
    testWidgets(
      'in-player VOD returns to live only while it owns the tune (replaced: $replaced)',
      (tester) async {
        PlatformDetection.setInterfaceLayout(InterfaceLayout.phone);
        final player = _Player();
        GetIt.instance.registerSingleton<PlaybackManager>(player);
        addTearDown(() => GetIt.instance.reset());
        var revision = 1;
        var retunes = 0;
        when(() => player.playbackRequestRevision).thenAnswer((_) => revision);
        when(() => player.bringupState)
            .thenReturn(const PlaybackBringupState.idle());
        when(() => player.playbackDeferredToExternalPlayer).thenReturn(false);
        when(
          () => player.playItems(
            any(),
            startPosition: Duration.zero,
            enableDirectPlay: false,
          ),
        ).thenAnswer((_) async {
          revision++;
        });
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) => Scaffold(
                body: VodBrowser(
                  group: (
                    kind: VodKind.movie,
                    shelf: VodShelf.group,
                    id: '7',
                    name: 'Films',
                  ),
                  api: api,
                  onPlaybackReturn: () async {
                    retunes++;
                  },
                  onBrowse: () {},
                  onClose: () {},
                ),
              ),
            ),
            GoRoute(
              path: Destinations.videoPlayer,
              builder: (_, _) => const Scaffold(body: Text('Playing')),
            ),
          ],
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(
          MaterialApp.router(
            routerConfig: router,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('New series'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Play'));
        await tester.pumpAndSettle();
        expect(find.text('Playing'), findsOneWidget);
        expect(revision, 2);
        if (replaced) revision++;
        router.pop();
        await tester.pumpAndSettle();
        expect(retunes, replaced ? 0 : 1);
        expect(find.text('New series'), findsOneWidget);
      },
    );
  }

  for (final shelf in [VodShelf.favorites, VodShelf.resume]) {
    testWidgets('removing a ${shelf.name} item preserves the next page', (
      tester,
    ) async {
      PlatformDetection.setInterfaceLayout(InterfaceLayout.phone);
      final saved = _SavedApi();
      await tester.pumpWidget(
        _app(
          VodBrowser(
            group: (kind: VodKind.movie, shelf: shelf, id: '', name: 'Saved'),
            api: saved,
            onBrowse: () {},
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(saved.starts, [0]);
      await tester.tap(find.text('Movie 0'));
      await tester.pumpAndSettle();
      final labels = AppLocalizations.of(
        tester.element(find.byType(VodBrowser)),
      );
      await tester.tap(
        find.text(
          shelf == VodShelf.favorites
              ? labels.contextMenuRemoveFromFavorites
              : labels.contextMenuMarkWatched,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Movie 0'), findsNothing);
      final scroll = tester.widget<GridView>(find.byType(GridView)).controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(saved.starts, [0, 59]);
      expect(find.text('Movie 60'), findsOneWidget);
    });
  }

  testWidgets(
    'favouriting an episode before the saved series advances the next offset',
    (tester) async {
      PlatformDetection.setInterfaceLayout(InterfaceLayout.phone);
      final saved = _SavedApi();
      saved.saved
        ..clear()
        ..addAll(
          List.generate(61, (i) => _SavedTitle(i + 100, kind: 'series')),
        );
      final key = GlobalKey<VodBrowserState>();
      await tester.pumpWidget(
        _app(
          VodBrowser(
            key: key,
            group: (
              kind: VodKind.series,
              shelf: VodShelf.favorites,
              id: '',
              name: 'Saved',
            ),
            api: saved,
            onBrowse: () {},
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      final labels = AppLocalizations.of(
        tester.element(find.byType(VodBrowser)),
      );
      for (final label in [
        'Movie 100',
        'Season 1',
        'Movie 1',
        labels.contextMenuAddToFavorites,
      ]) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      for (var i = 0; i < 2; i++) {
        key.currentState!.back();
        await tester.pumpAndSettle();
      }
      expect(find.text('Movie 1'), findsOneWidget);
      final scroll = tester.widget<GridView>(find.byType(GridView)).controller!;
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(saved.starts, [0, 61]);
      expect(
        tester
            .widget<GridView>(find.byType(GridView))
            .childrenDelegate
            .estimatedChildCount,
        62,
      );
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(
        find.text('Movie 160'),
        findsOneWidget,
        reason: tester
            .widgetList<MediaCard>(find.byType(MediaCard))
            .map((e) => e.title)
            .join(', '),
      );
    },
  );

  testWidgets('an in-flight favourites page is retried at its new offset', (
    tester,
  ) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.phone);
    final saved = _SavedApi()..pending = Completer<void>();
    await tester.pumpWidget(
      _app(
        VodBrowser(
          group: (
            kind: VodKind.movie,
            shelf: VodShelf.favorites,
            id: '',
            name: 'Saved',
          ),
          api: saved,
          onBrowse: () {},
          onClose: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    final scroll = tester.widget<GridView>(find.byType(GridView)).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(saved.starts, [0, 60]);
    await tester.tap(find.text('Movie 59'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    final labels = AppLocalizations.of(tester.element(find.byType(VodBrowser)));
    await tester.tap(find.text(labels.contextMenuRemoveFromFavorites));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(saved.saved, hasLength(60));
    saved.pending!.complete();
    await tester.pumpAndSettle();
    expect(saved.starts, [0, 60, 59]);
    expect(find.text('Movie 59'), findsNothing);
    expect(find.text('Movie 60'), findsOneWidget);
  });

  testWidgets('remote can open the saved movie menu and remove a favourite', (
    tester,
  ) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    final saved = _SavedApi();
    await tester.pumpWidget(
      _app(
        VodBrowser(
          group: (
            kind: VodKind.movie,
            shelf: VodShelf.favorites,
            id: '',
            name: 'Saved',
          ),
          api: saved,
          onBrowse: () {},
          onClose: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    expect(find.byIcon(Icons.movie_outlined), findsWidgets);
    expect(tester.widget<Text>(find.text('Movie 0')).maxLines, 2);
    final second = tester
        .widget<MediaCard>(find.byType(MediaCard).at(1))
        .focusNode!;
    await press(LogicalKeyboardKey.arrowRight);
    expect(second.hasPrimaryFocus, isTrue);
    await press(LogicalKeyboardKey.arrowUp);
    expect(second.hasFocus, isFalse);
    await press(LogicalKeyboardKey.arrowDown);
    expect(second.hasPrimaryFocus, isTrue);
    await press(LogicalKeyboardKey.arrowLeft);
    await press(LogicalKeyboardKey.select);
    final labels = AppLocalizations.of(tester.element(find.byType(VodBrowser)));
    expect(find.text(labels.resume), findsOneWidget);
    expect(find.text(labels.startOver), findsOneWidget);
    await press(LogicalKeyboardKey.arrowDown);
    await press(LogicalKeyboardKey.arrowDown);
    await press(LogicalKeyboardKey.select);
    expect(find.text('Movie 0'), findsNothing);
    expect(
      tester
          .widget<MediaCard>(find.byType(MediaCard).first)
          .focusNode!
          .hasPrimaryFocus,
      isTrue,
    );
  });

  for (final layout in [InterfaceLayout.phone, InterfaceLayout.tv]) {
    testWidgets(
      'series levels load on demand and Back restores selection on ${layout.name}',
      (tester) async {
        PlatformDetection.setInterfaceLayout(layout);
        server.multiple = true;
        final key = GlobalKey<VodBrowserState>();
        var closed = false;
        await tester.pumpWidget(
          _app(
            VodBrowser(
              key: key,
              api: api,
              group: _series,
              onBrowse: () {},
              onClose: () => closed = true,
            ),
          ),
        );
        await tester.pumpAndSettle();
        Future<void> choose(String name) async {
          expect(find.text(name), findsOneWidget);
          if (layout == InterfaceLayout.tv) {
            await tester.sendKeyEvent(LogicalKeyboardKey.select);
          } else {
            await tester.tap(find.text(name));
          }
          await tester.pumpAndSettle();
        }

        expect(server.pages, ['series']);
        if (layout == InterfaceLayout.tv) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.pumpAndSettle();
        }
        expect(find.byIcon(Icons.tv), findsNWidgets(2));
        final seriesCard = tester.widget<MediaCard>(
          find.ancestor(
            of: find.text('New series'),
            matching: find.byType(MediaCard),
          ),
        );
        await choose('New series');
        expect(seriesCard.focusNode!.canRequestFocus, isFalse);
        expect(find.text('New series'), findsOneWidget);
        expect(server.pages, ['series', 'season']);
        await choose('Season 1');
        expect(find.text('S1 E2 · Pilot'), findsOneWidget);
        key.currentState!.back();
        await tester.pumpAndSettle();
        expect(find.text('Season 1'), findsOneWidget);
        key.currentState!.back();
        await tester.pumpAndSettle();
        expect(find.text('New series'), findsOneWidget);
        if (layout == InterfaceLayout.tv) {
          final tile = tester.widget<MediaCard>(
            find.ancestor(
              of: find.text('New series'),
              matching: find.byType(MediaCard),
            ),
          );
          expect(tile.focusNode, same(seriesCard.focusNode));
          expect(tile.focusNode?.hasPrimaryFocus, isTrue);
        }
        expect(server.pages, ['series', 'season', 'episode']);
        expect(server.resolved, isFalse);
        expect(closed, isFalse);
        key.currentState!.back();
        expect(closed, isTrue);
      },
    );
  }
}
