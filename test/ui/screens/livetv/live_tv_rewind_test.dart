import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/services/log_service.dart';
import 'package:moonfin/data/services/user_data_sync.dart';
import 'package:moonfin/data/viewmodels/live_tv_guide_view_model.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/platform/pip_service.dart';
import 'package:moonfin/playback/native_apple_player_backend.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_channel_cell.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_program_cell.dart';
import 'package:moonfin/ui/screens/livetv/guide/guide_filter_picker.dart';
import 'package:moonfin/ui/screens/livetv/live_tv_guide_screen.dart';
import 'package:moonfin/ui/screens/livetv/channel_tune_observer.dart';
import 'package:moonfin/ui/screens/livetv/live_tv_player_screen.dart';
import 'package:moonfin/ui/screens/playback/appletv_livetv_player_host_screen.dart';
import 'package:moonfin/ui/screensaver/screensaver_controller.dart';
import 'package:moonfin/ui/widgets/live_tv/channel_carousel.dart';
import 'package:moonfin/ui/widgets/live_tv/channel_carousel_card.dart';
import 'package:moonfin/ui/widgets/live_tv/channel_carousel_overlay.dart';
import 'package:moonfin/ui/widgets/live_tv/live_tv_mini_player.dart';
import 'package:moonfin/util/platform_detection.dart';

import '../../../support/interface_layout.dart';

class _Client extends Mock implements MediaServerClient {}

class _LiveTvApi extends Mock implements LiveTvApi {}

class _GroupedLiveTvApi extends _LiveTvApi implements ChannelGroupApi {}

class _UserLibraryApi extends Mock implements UserLibraryApi {}

class _Log extends Fake implements LogService {
  @override
  void playback(
    String message, {
    LogLevel level = LogLevel.debug,
    Object? error,
  }) {}
}

class _Screensaver extends Fake implements ScreensaverController {
  @override
  void setPlaybackActive(bool active) {}

  @override
  void setNativePlayerPresented(bool presented) {}
}

class _Backend extends Fake implements PlayerBackend {
  LiveSeekWindow? window;
  final volumes = <double>[];

  @override
  LiveSeekWindow? get liveSeekWindow => window;

  @override
  Future<void> setVolume(double volume) async => volumes.add(volume);

  @override
  Stream<void> get tracksChangedStream => const Stream.empty();

  @override
  List<EmbeddedCaptionTrack> get embeddedCaptionTracks => const [];

  @override
  Future<void> configureSubtitleStyle({
    int? textColor,
    int? backgroundColor,
    int? strokeColor,
    double? fontSize,
    int? fontWeight,
    double? verticalOffset,
    double? strokeScale,
    int? shadowColor,
    double? shadowOffset,
    double? shadowBlur,
    String? fontFamily,
  }) async {}
}

class _Manager extends PlaybackManager {
  _Manager(this.fakeBackend);

  final _Backend fakeBackend;
  final seeks = <Duration>[];
  final playedChannels = <AggregatedItem>[];
  final playedChannelIds = <String>[];
  final resumes = <bool>[];
  var stops = 0;
  String? failedChannel;
  Future<void>? nextTuneReady;
  bool recoverNextTune = false;
  int _latestSession = 0;
  final _bringup = StreamController<PlaybackBringupState>.broadcast();
  PlaybackBringupState _testBringupState = const PlaybackBringupState.idle();

  @override
  PlaybackBringupState get bringupState => _testBringupState;

  void _publishBringup(PlaybackBringupState status) {
    _testBringupState = status;
    _bringup.add(status);
  }

  @override
  PlayerBackend? get backend => fakeBackend;

  @override
  Stream<PlaybackBringupState> get bringupStateStream => Stream.multi((c) {
    final sub = _bringup.stream.listen(c.add);
    // A null cancel future completes outside the fake clock and stalls the tune.
    c.onCancel = () {
      sub.cancel();
      return Future<void>.value();
    };
  }, isBroadcast: true);

  @override
  Future<void> playItems(
    List<dynamic> items, {
    int startIndex = 0,
    Duration startPosition = Duration.zero,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    String? mediaSourceId,
    bool pinMediaSource = false,
    bool audioSelectionExplicit = false,
    bool subtitleSelectionExplicit = false,
    bool enableDirectPlay = true,
    bool enableDirectStream = true,
    bool enableTranscoding = true,
    bool autoPlay = true,
    bool carryTrackSelections = false,
    bool stopCurrentAsFinished = false,
  }) async {
    final channel = items.first as AggregatedItem;
    playedChannels.add(channel);
    final id = channel.id;
    playedChannelIds.add(id);
    final session = ++_latestSession;
    _publishBringup(PlaybackBringupState(
      phase: PlaybackBringupPhase.opening,
      sessionToken: session,
      itemId: id,
    ));
    final waitForReady = nextTuneReady;
    nextTuneReady = null;
    final recovering = recoverNextTune;
    recoverNextTune = false;
    if (waitForReady != null) {
      state.setPlaying(false);
      await waitForReady;
    }
    if (session != _latestSession) return;
    if (recovering) {
      // A subtitle-free resolution retry stays in the same session.
      _publishBringup(PlaybackBringupState(
        phase: PlaybackBringupPhase.failed,
        sessionToken: session,
        itemId: id,
      ));
      await Future<void>.delayed(Duration.zero);
      if (session != _latestSession) return;
    }
    state.setPlaying(id != failedChannel);
    _publishBringup(PlaybackBringupState(
      phase: id == failedChannel
          ? PlaybackBringupPhase.failed
          : PlaybackBringupPhase.ready,
      sessionToken: session,
      itemId: id,
    ));
    if (recovering) {
      // Deliver the recovered state while playItems is still outstanding.
      await Future<void>.delayed(Duration.zero);
    }
  }

  @override
  Future<void> seekTo(Duration position) async {
    seeks.add(position);
    state.setPosition(position);
  }

  @override
  Future<void> resume() async {
    resumes.add(true);
    state.setPlaying(true);
  }

  @override
  Future<void> pause() async => state.setPlaying(false);

  @override
  Future<void> stop({bool userInitiated = true}) async {
    stops++;
  }
}

// Issue #1189: a live stream that keeps a window, like an internet channel's
// HLS playlist, can be rewound through it and brought back to live.
void main() {
  late _Manager manager;
  late _Backend backend;
  late _UserLibraryApi userLibrary;
  late AppLocalizations l10n;

  const twoHours = Duration(hours: 2);

  setUpAll(() async {
    l10n = await AppLocalizations.delegate.load(const Locale('en'));
  });

  setUp(() async {
    PlatformDetection.setTvMode(true);
    userDataSync.reset();
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    final liveTv = _LiveTvApi();
    when(
      () => liveTv.getGuide(
        channelIds: any(named: 'channelIds'),
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        userId: any(named: 'userId'),
      ),
    ).thenAnswer((_) async => const <String, dynamic>{'Items': []});
    when(liveTv.getTimers).thenAnswer((_) async => const <String, dynamic>{});
    userLibrary = _UserLibraryApi();
    when(() => userLibrary.markFavorite(any())).thenAnswer((_) async {});
    when(() => userLibrary.unmarkFavorite(any())).thenAnswer((_) async {});
    final client = _Client();
    when(() => client.userLibraryApi).thenReturn(userLibrary);
    when(() => client.baseUrl).thenReturn('http://server');
    when(() => client.userId).thenReturn('user');
    when(() => client.liveTvApi).thenReturn(liveTv);

    backend = _Backend();
    manager = _Manager(backend);
    GetIt.instance
      ..registerSingleton<PlaybackManager>(manager)
      ..registerSingleton<UserPreferences>(UserPreferences(store))
      ..registerSingleton<MediaServerClient>(client)
      ..registerSingleton<ScreensaverController>(_Screensaver())
      ..registerSingleton<PipService>(PipService())
      ..registerSingleton<LogService>(_Log())
      ..registerSingleton<UserRepository>(
        UserRepository()..setCurrentUser(
          PrivateUser(
            id: 'u1',
            name: 'Viewer',
            serverId: 's1',
            accessToken: 't',
            lastUsed: DateTime(2026),
            canManageLiveTv: true,
          ),
        ),
      );
  });

  tearDown(() async {
    PlatformDetection.setTvMode(false);
    userDataSync.reset();
    manager.dispose();
    await GetIt.instance.reset();
  });

  const ard = GuideChannel(id: 'ard', name: 'Das Erste', rawData: {'Type': 'TvChannel'});
  const zdf = GuideChannel(id: 'zdf', name: 'ZDF', rawData: {'Type': 'TvChannel'});
  const news24 = GuideChannel(id: 'news24', name: 'News 24', rawData: {'Type': 'TvChannel'});

  Future<void> pumpPlayer(
    WidgetTester tester, {
    List<GuideChannel> channels = const [ard, zdf],
    GuideFilterChoice guideFilter = (GuideFilter.all, null),
    TextDirection direction = TextDirection.ltr,
  }) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        builder: (context, child) => Directionality(
          textDirection: direction,
          child: child!,
        ),
        home: LiveTvPlayerScreen(
          channels: channels,
          startIndex: 0,
          guideFilter: guideFilter,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> hideControls(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 6));
    expect(find.byTooltip(l10n.liveTvJumpToLive), findsNothing);
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await tester.pump();
  }

  testWidgets('favorite control toggles the channel and follows tuning', (
    tester,
  ) async {
    await pumpPlayer(tester);
    final favorite = find.byTooltip(l10n.favoriteChannel);
    expect(favorite, findsOneWidget);
    expect(tester.widget<Icon>(find.descendant(
      of: favorite, matching: find.byIcon(Icons.favorite_border),
    )).color, Colors.white);

    await tester.tap(favorite);
    await tester.pump();
    verify(() => userLibrary.markFavorite('ard')).called(1);
    final unfavorite = find.byTooltip(l10n.unfavoriteChannel);
    expect(unfavorite, findsOneWidget);
    expect(tester.widget<Icon>(find.descendant(
      of: unfavorite, matching: find.byIcon(Icons.favorite),
    )).color, Theme.of(tester.element(unfavorite)).colorScheme.error);

    await press(tester, LogicalKeyboardKey.channelUp);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip(l10n.favoriteChannel), findsOneWidget);
    // Two channels: Channel Up wraps back to the favorited first one.
    await press(tester, LogicalKeyboardKey.channelUp);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip(l10n.unfavoriteChannel), findsOneWidget);
    await tester.tap(find.byTooltip(l10n.unfavoriteChannel));
    await tester.pump();
    verify(() => userLibrary.unmarkFavorite('ard')).called(1);
    expect(find.byTooltip(l10n.favoriteChannel), findsOneWidget);
  });

  void stubGuideGroups({
    List<Map<String, dynamic>> programs = const [],
    Set<String>? regularChannelIds,
    String ardNumber = '1',
    Map<String, Set<String>> groups = const {
      'ard': {'Sports'},
      'zdf': {'News'},
      'news24': {'News'},
    },
  }) {
    final client = GetIt.instance<MediaServerClient>();
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    final channels = [
      {'Id': 'ard', 'Name': 'Das Erste', 'Type': 'TvChannel', 'ChannelNumber': ardNumber},
      {'Id': 'zdf', 'Name': 'ZDF', 'Type': 'TvChannel', 'ChannelNumber': '2'},
      {'Id': 'news24', 'Name': 'News 24', 'Type': 'TvChannel', 'ChannelNumber': '3'},
    ];
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => ChannelGroupLineup(groups, channels: channels),
    );
    when(
      () => api.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
      ),
    ).thenAnswer((_) async => {
      'Items': [
        for (final channel in channels)
          if (regularChannelIds?.contains(channel['Id']) ?? true) channel,
      ],
    });
    when(
      () => api.getGuide(
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        channelIds: any(named: 'channelIds'),
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        userId: any(named: 'userId'),
      ),
    ).thenAnswer((invocation) async {
      final ids = invocation.namedArguments[#channelIds] as List<String>?;
      return {
        'Items': [
          for (final program in programs)
            if (ids == null || ids.contains(program['ChannelId'])) program,
        ],
      };
    });
    when(api.getTimers).thenAnswer((_) async => const {});
  }

  testWidgetsWithLayout(InterfaceLayout.tv, 'initial Favorites First sorting preserves the starting station', (
    tester,
  ) async {
    stubGuideGroups();
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvChannelSortBy,
      ChannelSortBy.favoritesFirst,
    );
    userDataSync.publish('zdf', {'IsFavorite': true});
    const lineup = [
      GuideChannel(id: 'ard', name: 'Das Erste', number: '1', rawData: {'Type': 'TvChannel'}),
      GuideChannel(id: 'zdf', name: 'ZDF', number: '2', rawData: {'Type': 'TvChannel'}),
      GuideChannel(id: 'news24', name: 'News 24', number: '3', rawData: {'Type': 'TvChannel'}),
    ];
    await pumpPlayer(tester, channels: lineup);
    expect(manager.playedChannelIds, ['ard']);

    await press(tester, LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    final strip = tester.widget<ChannelCarousel>(find.byType(ChannelCarousel));
    expect(strip.channels.map((card) => card.channelId), ['zdf', 'ard', 'news24']);
    expect(strip.channels[strip.initialIndex].channelId, 'ard');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'an older startup timeout cannot interrupt a new tune to the same station', (
    tester,
  ) async {
    const sports = (GuideFilter.all, 'Sports');
    stubGuideGroups();
    final startingTune = Completer<void>();
    manager.nextTuneReady = startingTune.future;
    await pumpPlayer(tester);
    expect(manager.playedChannelIds, ['ard']);
    await tester.pump(const Duration(seconds: 2));

    await tester.tap(find.byTooltip(l10n.guide));
    await tester.pumpAndSettle();
    final guide = find.byType(LiveTvGuideScreen);
    await tester.tap(find.descendant(of: guide, matching: find.byTooltip(l10n.filters)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<GuideFilterChoice>(sports)));
    await tester.pumpAndSettle();
    final replacement = Completer<void>();
    manager.nextTuneReady = replacement.future;
    await tester.tap(find.descendant(
      of: guide,
      matching: find.byWidgetPredicate(
        (widget) => widget is GestureDetector && widget.key == const ValueKey('ard'),
      ),
    ));
    await tester.pump();
    expect(manager.playedChannelIds, ['ard', 'ard']);

    await tester.pump(channelTuneTimeout - const Duration(seconds: 1));
    expect(find.text(l10n.retry), findsNothing);
    startingTune.complete();
    replacement.complete();
    await tester.pumpAndSettle();
    expect(find.text(l10n.retry), findsNothing);
    expect(manager.bringupState.phase, PlaybackBringupPhase.ready);
    expect(manager.bringupState.itemId, 'ard');
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'in-player tune updates an open carousel when the same group members changed',
    (tester) async {
      const sports = (GuideFilter.all, 'Sports');
      final now = DateTime.now();
      stubGuideGroups(
        regularChannelIds: const {'ard', 'zdf'},
        programs: [
          {
            'Id': 'new-station-program',
            'ChannelId': 'news24',
            'Name': 'Live update',
            'StartDate': now
                .subtract(const Duration(minutes: 30))
                .toIso8601String(),
            'EndDate': now.add(const Duration(hours: 1)).toIso8601String(),
          },
        ],
        groups: const {
          'ard': {'Sports'},
          'zdf': {'News'},
          'news24': {'Sports'},
        },
      );
      // The player has its old snapshot. Reopening the guide now gets the updated group.
      await pumpPlayer(tester, channels: const [ard, zdf], guideFilter: sports);
      await tester.pump(const Duration(seconds: 1));
      final liveTv = GetIt.instance<MediaServerClient>().liveTvApi;
      verify(() => liveTv.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: 'user',
      )).called(1);
      verifyNever(() => liveTv.getGuide(
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        channelIds: any(named: 'channelIds', that: anyOf(isNull, contains('news24'))),
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        userId: 'user',
      ));
      final ready = Completer<void>();
      manager.nextTuneReady = ready.future;
      await tester.tap(find.byTooltip(l10n.guide));
      await tester.pumpAndSettle();
      final guide = find.byType(LiveTvGuideScreen);
      expect(tester.widget<LiveTvGuideScreen>(guide).initialFilter, sports);
      final rows = find.byType(EpgChannelCell);
      expect(tester.widgetList<EpgChannelCell>(rows).map((row) => row.name), [
        'Das Erste',
        'News 24',
      ]);
      await tester.tap(find.widgetWithText(EpgChannelCell, 'News 24'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await press(tester, LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      final carousel = find.byType(ChannelCarousel);
      Iterable<String> visibleIds() => tester
          .widget<ChannelCarousel>(carousel)
          .channels
          .map((card) => card.channelId);
      expect(visibleIds(), ['ard', 'zdf']);
      ready.complete();
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds, ['ard', 'news24']);
      expect(
        MediaStreamResolver.isLiveTvItem(manager.playedChannels.last),
        isTrue,
      );
      expect(visibleIds(), ['ard', 'news24']);
      final strip = tester.widget<ChannelCarousel>(carousel);
      expect(strip.channels[strip.initialIndex].channelId, 'news24');
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      final added = tester
          .widget<ChannelCarousel>(carousel)
          .channels
          .singleWhere((card) => card.channelId == 'news24');
      expect(added.programTitle, 'Live update');
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'carousel Right and Channel Up both follow the committed guide order',
    (tester) async {
      const sports = (GuideFilter.all, 'Sports');
      stubGuideGroups(
        ardNumber: '5',
        groups: const {
          'ard': {'Sports'},
          'news24': {'Sports'},
          'zdf': {'Sports'},
        },
      );
      await pumpPlayer(
        tester,
        guideFilter: sports,
        channels: const [
          GuideChannel(id: 'ard', name: 'Das Erste', number: '1', rawData: {'Type': 'TvChannel'}),
          GuideChannel(id: 'zdf', name: 'ZDF', number: '2', rawData: {'Type': 'TvChannel'}),
          GuideChannel(id: 'news24', name: 'News 24', number: '3', rawData: {'Type': 'TvChannel'}),
        ],
      );
      // The player has already created its number-sorted carousel. The
      // newly opened guide uses the current preference and the new numbers.
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvChannelSortBy,
        ChannelSortBy.name,
      );
      final ready = Completer<void>();
      manager.nextTuneReady = ready.future;
      await tester.tap(find.byTooltip(l10n.guide));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(EpgChannelCell, 'News 24'));
      await tester.pump(const Duration(milliseconds: 100));
      await press(tester, LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      final carousel = find.byType(ChannelCarousel);
      ChannelCarousel strip() => tester.widget<ChannelCarousel>(carousel);
      expect(strip().channels.map((entry) => entry.channelId), [
        'ard', 'zdf', 'news24',
      ]);

      ready.complete();
      await tester.pumpAndSettle();
      expect(strip().channels.map((entry) => entry.channelId), [
        'ard', 'news24', 'zdf',
      ]);
      expect(strip().channels[strip().initialIndex].channelId, 'news24');
      await press(tester, LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds.last, 'zdf');

      await tester.sendKeyEvent(
        LogicalKeyboardKey.channelDown,
        physicalKey: PhysicalKeyboardKey.f12,
      );
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds.last, 'news24');
      await tester.sendKeyEvent(
        LogicalKeyboardKey.channelUp,
        physicalKey: PhysicalKeyboardKey.f12,
      );
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds, ['ard', 'news24', 'zdf', 'news24', 'zdf']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'Favorites First reorders both controls without changing the playing station',
    (tester) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvChannelSortBy,
        ChannelSortBy.favoritesFirst,
      );
      await pumpPlayer(tester, channels: const [ard, news24, zdf]);
      await press(tester, LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      userDataSync.publish('zdf', {'IsFavorite': true});
      await tester.pumpAndSettle();

      final strip = tester.widget<ChannelCarousel>(find.byType(ChannelCarousel));
      expect(strip.channels.map((entry) => entry.channelId), [
        'zdf', 'ard', 'news24',
      ]);
      expect(strip.channels[strip.initialIndex].channelId, 'ard');
      expect(manager.playedChannelIds, ['ard']);

      await press(tester, LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(
        LogicalKeyboardKey.channelDown,
        physicalKey: PhysicalKeyboardKey.f12,
      );
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds, ['ard', 'zdf']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'the committed tune keeps a Favorites First reorder made while it was pending',
    (tester) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvChannelSortBy,
        ChannelSortBy.favoritesFirst,
      );
      const sports = (GuideFilter.all, 'Sports');
      stubGuideGroups(groups: const {
        'ard': {'Sports'},
        'news24': {'Sports'},
        'zdf': {'Sports'},
      });
      await pumpPlayer(tester, channels: const [ard, zdf, news24], guideFilter: sports);
      final ready = Completer<void>();
      manager.nextTuneReady = ready.future;
      await tester.tap(find.byTooltip(l10n.guide));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
      await tester.pump();
      expect(manager.playedChannelIds, ['ard', 'zdf']);

      userDataSync.publish('zdf', {'IsFavorite': true});
      await tester.pump();
      ready.complete();
      await tester.pumpAndSettle();
      expect(
        GetIt.instance<UserPreferences>().get(UserPreferences.liveTvLastChannelId),
        'zdf',
      );

      await tester.sendKeyEvent(
        LogicalKeyboardKey.channelUp,
        physicalKey: PhysicalKeyboardKey.f12,
      );
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds, ['ard', 'zdf', 'ard']);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgetsWithLayout(InterfaceLayout.tv, 'RTL in-player picker leaves the video on screen', (
    tester,
  ) async {
    const sports = (GuideFilter.all, 'Sports');
    stubGuideGroups();
    await pumpPlayer(
      tester,
      channels: const [ard],
      guideFilter: sports,
      direction: TextDirection.rtl,
    );
    await tester.tap(find.byTooltip(l10n.guide));
    await tester.pumpAndSettle();
    final guide = find.byType(LiveTvGuideScreen);
    // The fake backend renders the video surface as a black placeholder.
    final video = find.byWidgetPredicate(
      (widget) => widget is AnimatedPositioned && widget.child is ColoredBox,
    );
    expect(video, findsOneWidget);
    final preview = find.byType(LiveTvMiniPlayer);
    final initial = tester.getRect(video);
    expect(initial, tester.getRect(preview));
    expect(initial.left, greaterThanOrEqualTo(0));
    expect(initial.width, LiveTvGuideScreen.miniPlayerVideoWidth);
    expect(initial.height, LiveTvGuideScreen.miniPlayerVideoHeight);
    await tester.tap(
      find.descendant(of: guide, matching: find.byTooltip(l10n.filters)),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<GuideFilterChoice>(sports)),
      findsOneWidget,
    );
    final picker = tester.getRect(find.byType(GuideFilterPicker));
    final shifted = tester.getRect(video);
    expect(shifted, tester.getRect(preview));
    expect(shifted.left, greaterThanOrEqualTo(0));
    expect(
      initial.right,
      closeTo(1920 - LiveTvGuideScreen.miniPlayerVideoLeft, 0.1),
    );
    expect(
      shifted.right,
      closeTo(picker.left - LiveTvGuideScreen.miniPlayerVideoLeft, 0.1),
    );
    expect(shifted.size, initial.size);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'Movies guide shows the actual live programme on the mini-player',
    (tester) async {
      final now = DateTime.now();
      final movie = {
        'Id': 'movie',
        'ChannelId': 'ard',
        'Name': 'Later Movie',
        'IsMovie': true,
        'StartDate': now.add(const Duration(minutes: 20)).toIso8601String(),
        'EndDate': now.add(const Duration(hours: 2)).toIso8601String(),
      };
      stubGuideGroups(
        programs: [
          {
            'Id': 'news',
            'ChannelId': 'ard',
            'Name': 'Live News',
            'StartDate': now.subtract(const Duration(minutes: 10)).toIso8601String(),
            'EndDate': now.add(const Duration(minutes: 20)).toIso8601String(),
          },
          movie,
        ],
      );
      final api = GetIt.instance<MediaServerClient>().liveTvApi;
      when(
        () => api.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          isMovie: true,
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((_) async => {'Items': [movie]});
      const movies = (GuideFilter.movies, null);
      await pumpPlayer(tester, channels: const [ard], guideFilter: movies);
      await tester.tap(find.byTooltip(l10n.guide));
      await tester.pumpAndSettle();

      final guide = tester.widget<LiveTvGuideScreen>(find.byType(LiveTvGuideScreen));
      final preview = tester.widget<LiveTvMiniPlayer>(find.byType(LiveTvMiniPlayer));
      expect(guide.initialFilter, movies);
      expect(find.widgetWithText(EpgProgramCell, 'Later Movie'), findsWidgets);
      expect(preview.programTitle, 'Live News');
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final direction in TextDirection.values) {
    testWidgetsWithLayout(
      InterfaceLayout.desktop,
      'a narrow player opens a modal picker without shifting the video ($direction)',
      (tester) async {
        stubGuideGroups();
        await pumpPlayer(tester, direction: direction);
        await tester.tap(find.byTooltip(l10n.guide));
        await tester.pumpAndSettle();
        final guide = find.byType(LiveTvGuideScreen);
        final filters = find.descendant(
          of: guide,
          matching: find.byTooltip(l10n.filters),
        );
        await tester.tap(filters);
        await tester.pumpAndSettle();
        expect(tester.widget<GuideFilterPicker>(find.byType(GuideFilterPicker)).sidePanel, isTrue);
        tester.view.physicalSize = const Size(600, 450);
        await tester.pumpAndSettle();
        expect(find.byType(GuideFilterPicker), findsNothing);
        final video = find.byWidgetPredicate(
          (widget) => widget is AnimatedPositioned && widget.child is ColoredBox,
        );
        final initial = tester.getRect(video);
        await tester.tap(
          find.descendant(of: guide, matching: find.byTooltip(l10n.filters)),
        );
        await tester.pumpAndSettle();

        final picker = tester.widget<GuideFilterPicker>(find.byType(GuideFilterPicker));
        expect(picker.sidePanel, isFalse);
        expect(tester.getRect(video), initial);
        expect(initial.left, greaterThanOrEqualTo(0));
        expect(initial.right, lessThanOrEqualTo(600));
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'carousel does not retry the same failed station as its rollback',
    (tester) async {
      stubGuideGroups();
      await pumpPlayer(tester, channels: const [ard, news24]);
      manager.failedChannel = zdf.id;
      await tester.tap(find.byTooltip(l10n.guide));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
      await tester.pumpAndSettle();
      expect(find.text(l10n.retry), findsOneWidget);

      manager.failedChannel = ard.id;
      await press(tester, LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      expect(manager.playedChannelIds, ['ard', 'zdf', 'ard']);
      expect(find.byType(ChannelCarouselOverlay), findsNothing);
      expect(find.text(l10n.retry), findsOneWidget);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'LiveTvRetry');

      manager.failedChannel = null;
      await press(tester, LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds, ['ard', 'zdf', 'ard', 'ard']);
      expect(find.text(l10n.retry), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'carousel rollback does not reuse a failed guide station program',
    (tester) async {
      final now = DateTime.now();
      stubGuideGroups(programs: [
        {
          'Id': 'zdf-bulletin',
          'ChannelId': 'zdf',
          'Name': 'ZDF bulletin',
          'StartDate': now.subtract(const Duration(minutes: 15)).toIso8601String(),
          'EndDate': now.add(const Duration(hours: 1)).toIso8601String(),
        },
      ]);
      await pumpPlayer(tester, channels: const [ard, news24]);
      manager.failedChannel = zdf.id;
      await tester.tap(find.byTooltip(l10n.guide));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
      await tester.pumpAndSettle();
      expect(find.text(l10n.retry), findsOneWidget);

      await tester.pump(const Duration(minutes: 1));
      await tester.pumpAndSettle();
      final api = GetIt.instance<MediaServerClient>().liveTvApi;
      verify(() => api.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: ['zdf'],
        fields: 'Overview',
        enableTotalRecordCount: false,
        userId: 'user',
      )).called(1);
      when(() => api.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: ['ard'],
        fields: 'Overview',
        enableTotalRecordCount: false,
        userId: 'user',
      )).thenThrow(TimeoutException('rollback schedule'));

      manager.failedChannel = news24.id;
      await press(tester, LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds, ['ard', 'zdf', 'news24', 'ard']);
      final overlay = tester.widget<ChannelCarouselOverlay>(
        find.byType(ChannelCarouselOverlay),
      );
      overlay.onShowControls();
      await tester.pump();
      expect(find.byTooltip(l10n.guide), findsOneWidget);
      expect(find.text('Das Erste'), findsOneWidget);
      expect(find.text('ZDF bulletin'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'the embedded picker restores a channel after a delayed category load',
    (tester) async {
      stubGuideGroups();
      final api = GetIt.instance<MediaServerClient>().liveTvApi;
      final movies = Completer<Map<String, dynamic>>();
      var moviesStarted = false;
      when(
        () => api.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          isMovie: true,
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((_) {
        moviesStarted = true;
        return movies.future;
      });
      await pumpPlayer(tester);
      await tester.tap(find.byTooltip(l10n.guide));
      await tester.pumpAndSettle();
      final guide = find.byType(LiveTvGuideScreen);
      await tester.tap(
        find.descendant(of: guide, matching: find.byTooltip(l10n.filters)),
      );
      await tester.pumpAndSettle();
      final picker = find.byType(GuideFilterPicker);
      expect(tester.widget<GuideFilterPicker>(picker).sidePanel, isTrue);
      await tester.tap(
        find.descendant(
          of: picker,
          matching: find.byKey(
            const ValueKey<GuideFilterChoice>((GuideFilter.movies, null)),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(moviesStarted, isTrue);

      final now = DateTime.now();
      movies.complete({
        'Items': [
          {
            'Id': 'movie',
            'ChannelId': 'ard',
            'Name': 'Movie',
            'IsMovie': true,
            'StartDate': now
                .subtract(const Duration(minutes: 10))
                .toIso8601String(),
            'EndDate': now.add(const Duration(hours: 1)).toIso8601String(),
          },
        ],
      });
      await tester.pumpAndSettle();
      final rows = tester.widgetList<EpgChannelCell>(find.byType(EpgChannelCell));
      expect(rows.map((row) => row.name), ['Das Erste']);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'GuideChannel:0');
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final attempt in [
    'success',
    'failure',
    'retry',
    'late',
    'carousel',
    'carousel failure',
    'recovery',
  ]) {
    testWidgetsWithLayout(
      InterfaceLayout.tv,
      'in-player group changes the lineup after a successful tune ($attempt)',
      (tester) async {
        const sports = (GuideFilter.all, 'Sports');
        const news = (GuideFilter.all, 'News');
        final openCarousel =
            attempt == 'carousel' || attempt == 'carousel failure';
        stubGuideGroups(
          regularChannelIds: openCarousel ? const {'ard', 'news24'} : null,
        );
        await pumpPlayer(
          tester,
          channels: openCarousel ? const [ard, news24] : const [ard],
          guideFilter: sports,
        );
        final ready = attempt == 'late' || openCarousel
            ? Completer<void>()
            : null;
        manager.nextTuneReady = ready?.future;
        if (attempt == 'failure' || attempt == 'retry') {
          manager.failedChannel = zdf.id;
        }
        if (attempt == 'recovery') manager.recoverNextTune = true;

        await tester.tap(find.byTooltip(l10n.guide));
        await tester.pumpAndSettle();
        final guide = find.byType(LiveTvGuideScreen);
        expect(tester.widget<LiveTvGuideScreen>(guide).initialFilter, sports);
        await tester.tap(
          find.descendant(of: guide, matching: find.byTooltip(l10n.filters)),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey<GuideFilterChoice>(news)));
        await tester.pumpAndSettle();
        expect(manager.playedChannelIds, ['ard']);
        final rows = find.byType(EpgChannelCell);
        expect(tester.widgetList<EpgChannelCell>(rows).map((row) => row.name), [
          'ZDF',
          'News 24',
        ]);
        await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        final prefs = GetIt.instance<UserPreferences>();
        expect(
          prefs.get(UserPreferences.liveTvLastChannelId),
          attempt == 'success' || attempt == 'recovery' ? 'zdf' : 'ard',
        );

        if (openCarousel) {
          await press(tester, LogicalKeyboardKey.arrowUp);
          await tester.pumpAndSettle();
          final carousel = find.byType(ChannelCarousel);
          Iterable<String> visibleIds() => tester
              .widget<ChannelCarousel>(carousel)
              .channels
              .map((card) => card.channelId);
          expect(visibleIds(), ['ard', 'news24']);
          if (attempt == 'carousel failure') {
            ready!.completeError(StateError('held guide tune failed'));
            await tester.pumpAndSettle();
            expect(find.text(l10n.retry), findsNothing);

            await press(tester, LogicalKeyboardKey.escape);
            await tester.pumpAndSettle();
            expect(carousel, findsNothing);
            expect(find.text(l10n.retry), findsOneWidget);
            expect(FocusManager.instance.primaryFocus?.debugLabel, 'LiveTvRetry');
            await press(tester, LogicalKeyboardKey.select);
            await tester.pumpAndSettle();
            expect(manager.playedChannelIds, ['ard', 'zdf', 'zdf']);
            expect(find.text(l10n.retry), findsNothing);
            expect(prefs.get(UserPreferences.liveTvLastChannelId), 'zdf');
            await tester.pumpWidget(const SizedBox());
            return;
          }
          await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
          try {
            ready!.complete();
            await tester.pumpAndSettle();
            expect(prefs.get(UserPreferences.liveTvLastChannelId), 'zdf');
            expect(visibleIds(), ['zdf', 'news24']);
            await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
            await tester.pump();
            final centered = find.byWidgetPredicate(
              (widget) => widget is ChannelCarouselCard && widget.centered,
            );
            expect(tester.widget<ChannelCarouselCard>(centered).channelName, 'ZDF');
          } finally {
            await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
          }
          await press(tester, LogicalKeyboardKey.arrowRight);
          await tester.pumpAndSettle();
          await press(tester, LogicalKeyboardKey.select);
          await tester.pumpAndSettle();
          expect(manager.playedChannelIds, ['ard', 'zdf', 'news24']);
          expect(carousel, findsNothing);
          await tester.pumpWidget(const SizedBox());
          return;
        }
        if (ready != null) {
          await tester.pump(channelTuneTimeout);
          expect(find.text(l10n.retry), findsOneWidget);
          ready.complete();
          await tester.pump();
          expect(find.text(l10n.retry), findsNothing);
        }
        if (attempt == 'retry') {
          manager.failedChannel = null;
          await tester.tap(find.text(l10n.retry));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
        }
        await press(tester, LogicalKeyboardKey.channelUp);
        expect(manager.playedChannelIds, [
          'ard',
          'zdf',
          if (attempt == 'retry') 'zdf',
          attempt == 'failure' ? 'ard' : 'news24',
        ]);
        await tester.tap(find.byTooltip(l10n.guide));
        await tester.pump();
        expect(
          tester.widget<LiveTvGuideScreen>(guide).initialFilter,
          attempt == 'failure' ? sports : news,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  for (final up in [false, true]) {
    testWidgetsWithLayout(InterfaceLayout.tv, 'channel stepping starts from a failed guide tune (up: $up)', (
      tester,
    ) async {
      stubGuideGroups();
      await pumpPlayer(tester, channels: const [ard, zdf, news24]);
      await tester.tap(find.byTooltip(l10n.guide));
      await tester.pumpAndSettle();
      manager.failedChannel = zdf.id;
      await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
      await tester.pumpAndSettle();

      expect(manager.playedChannelIds, ['ard', 'zdf']);
      expect(find.text(l10n.retry), findsOneWidget);
      final prefs = GetIt.instance<UserPreferences>();
      expect(prefs.get(UserPreferences.liveTvLastChannelId), 'ard');

      await press(tester, up ? LogicalKeyboardKey.channelUp : LogicalKeyboardKey.channelDown);
      await tester.pumpAndSettle();

      final destination = up ? 'news24' : 'ard';
      expect(manager.playedChannelIds, ['ard', 'zdf', destination]);
      expect(prefs.get(UserPreferences.liveTvLastChannelId), destination);
      await tester.pumpWidget(const SizedBox());
    });
  }

  final nativeTune = ValueVariant<String>({'retry', 'late ready', 'recovery', 'dispose during resume'});
  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'native guide tune keeps metadata and favorites with the requested channel',
    (tester) async {
      final now = DateTime.now();
      stubGuideGroups(
        regularChannelIds: nativeTune.currentValue == 'late ready'
            ? const {'zdf'}
            : const {'ard', 'zdf'},
        programs: [
          for (final (id, channel, title) in [
            ('morning-sports', 'ard', 'Morning Sports'),
            ('late-news', 'news24', 'Late News'),
          ])
            {
              'Id': id,
              'ChannelId': channel,
              'Name': title,
              'StartDate': now.subtract(const Duration(hours: 1)).toIso8601String(),
              'EndDate': now.add(const Duration(hours: 1)).toIso8601String(),
            },
        ],
      );
      const sports = (GuideFilter.all, 'Sports');
      const news = (GuideFilter.all, 'News');
      const control = MethodChannel('moonfin/native_apple_player_control');
      const events = MethodChannel('moonfin/native_apple_player_events');
      final messenger = tester.binding.defaultBinaryMessenger;
      var metadata = <dynamic, dynamic>{};
      final retryAlerts = <Map<dynamic, dynamic>>[];
      final leaveDuringResume = nativeTune.currentValue == 'dispose during resume';
      final resumeStarted = Completer<void>();
      final finishResume = Completer<void>();
      messenger.setMockMethodCallHandler(events, (_) async => null);
      messenger.setMockMethodCallHandler(control, (call) async {
        if (call.method == 'resume' && leaveDuringResume) {
          resumeStarted.complete();
          await finishResume.future;
        }
        if (call.method == 'setUiMetadata') metadata = call.arguments as Map;
        if (call.method == 'showMessage') retryAlerts.add(call.arguments as Map);
        return null;
      });
      final native = NativeApplePlayerBackend(
        GetIt.instance<UserPreferences>(),
      );
      GetIt.instance.registerSingleton<NativeApplePlayerBackend>(native);
      addTearDown(() {
        native.dispose();
        messenger.setMockMethodCallHandler(events, null);
        messenger.setMockMethodCallHandler(control, null);
      });
      Future<void> sendAction(Map<String, Object> action) async {
        await messenger.handlePlatformMessage(
          events.name,
          const StandardMethodCodec().encodeSuccessEnvelope(action),
          (_) {},
        );
        await tester.pump();
      }

      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: const AppleTvLiveTvPlayerHostScreen(
            channels: [ard],
            startIndex: 0,
            guideFilter: sports,
          ),
        ),
      );
      await tester.pump();
      await sendAction({'event': 'presented'});
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 500));
      expect(metadata['topSubtitle'], 'Morning Sports');
      await sendAction({'event': 'openGuide'});
      await tester.pumpAndSettle();
      final guide = find.byType(LiveTvGuideScreen);
      expect(tester.widget<LiveTvGuideScreen>(guide).initialFilter, sports);
      await tester.tap(
        find.descendant(of: guide, matching: find.byTooltip(l10n.filters)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<GuideFilterChoice>(news)));
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds, ['ard']);
      if (leaveDuringResume) {
        await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
        await tester.pumpAndSettle();
        expect(resumeStarted.isCompleted, isTrue);
        expect(manager.playedChannelIds, ['ard']);

        await tester.pumpWidget(const SizedBox());
        finishResume.complete();
        await tester.pumpAndSettle();

        expect(manager.playedChannelIds, ['ard']);
        return;
      }
      final lateReady = nativeTune.currentValue == 'late ready'
          ? Completer<void>()
          : null;
      final recovering = nativeTune.currentValue == 'recovery';
      if (recovering) {
        manager.recoverNextTune = true;
      } else if (lateReady == null) {
        manager.failedChannel = 'zdf';
      }
      manager.nextTuneReady = lateReady?.future;
      await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds, ['ard', 'zdf']);
      expect(
        MediaStreamResolver.isLiveTvItem(manager.playedChannels.last),
        isTrue,
      );
      if (recovering) {
        expect(retryAlerts, isEmpty);
        expect(
          GetIt.instance<UserPreferences>().get(
            UserPreferences.liveTvLastChannelId,
          ),
          'zdf',
        );
        final cards = (metadata['channelList'] as List).cast<Map>();
        expect(cards.map((card) => card['id']), ['zdf', 'news24']);
        await tester.pumpWidget(const SizedBox());
        return;
      }
      if (lateReady != null) await tester.pump(channelTuneTimeout);
      expect(retryAlerts.single['actionLabel'], l10n.retry);
      expect(
        GetIt.instance<UserPreferences>().get(
          UserPreferences.liveTvLastChannelId,
        ),
        'ard',
      );
      expect(metadata['topTitle'], 'ZDF');
      expect(metadata['topSubtitle'], isEmpty);
      final committed = (metadata['channelList'] as List).cast<Map>();
      expect(committed.single['id'], 'ard');
      expect(committed.single['selected'], isTrue);
      await sendAction({'event': 'toggleFavorite'});
      expect(metadata['isFavorite'], isTrue);
      await sendAction({'event': 'toggleFavorite'});
      expect(metadata['isFavorite'], isFalse);
      verify(() => userLibrary.markFavorite('zdf')).called(1);
      verify(() => userLibrary.unmarkFavorite('zdf')).called(1);

      if (lateReady == null) {
        manager.failedChannel = null;
        await sendAction({'event': 'messageAction'});
      } else {
        final previousSession = manager.bringupState.sessionToken!;
        final retryReady = Completer<void>();
        manager.nextTuneReady = retryReady.future;
        await sendAction({'event': 'messageAction'});
        expect(manager.bringupState.sessionToken, greaterThan(previousSession));
        await tester.pump(channelTuneTimeout);
        expect(retryAlerts, hasLength(2));
        expect(retryAlerts.last['actionLabel'], l10n.retry);
        lateReady.complete();
        // Even a ready event for the same station cannot confirm a newer tune.
        manager._bringup.add(
          PlaybackBringupState(
            phase: PlaybackBringupPhase.ready,
            sessionToken: previousSession,
            itemId: 'zdf',
          ),
        );
        await tester.pump();
        expect((metadata['channelList'] as List).single['id'], 'ard');
        retryReady.complete();
      }
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 500));
      final cards = (metadata['channelList'] as List).cast<Map>();
      expect(
        GetIt.instance<UserPreferences>().get(
          UserPreferences.liveTvLastChannelId,
        ),
        'zdf',
      );
      expect(cards.map((card) => card['id']), ['zdf', 'news24']);
      expect(cards.singleWhere((card) => card['selected'] == true)['id'], 'zdf');
      expect(
        cards.singleWhere((card) => card['id'] == 'news24')['programName'],
        'Late News',
      );
      if (lateReady != null) {
        // A delayed Retry action must not restart a channel already playing.
        await sendAction({'event': 'messageAction'});
      }
      await sendAction({'event': 'selectChannel', 'channelId': 'news24'});
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(manager.playedChannelIds, [
        'ard',
        'zdf',
        'zdf',
        'news24',
      ]);
      await sendAction({'event': 'openGuide'});
      await tester.pumpAndSettle();
      expect(tester.widget<LiveTvGuideScreen>(guide).initialFilter, news);
      await tester.pumpWidget(const SizedBox());
    },
    variant: nativeTune,
  );

  testWidgets('Channel Up works off TV too', (tester) async {
    PlatformDetection.setTvMode(false);
    await pumpPlayer(tester);
    await tester.tap(find.byTooltip(l10n.favoriteChannel));
    await tester.pump();

    await press(tester, LogicalKeyboardKey.channelUp);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip(l10n.favoriteChannel), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  /// The player pushed over [from], as the guide and Home open it.
  Future<GoRouter> pumpRoutedPlayer(WidgetTester tester, String from) async {
    // Leaving the player resets orientation, which waits on the platform.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (_) async => null,
    );
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final router = GoRouter(
      initialLocation: from,
      routes: [
        for (final path in [Destinations.home, Destinations.liveTvGuide])
          GoRoute(path: path, builder: (_, _) => Text('page $path')),
        GoRoute(
          path: Destinations.liveTvPlayer,
          builder: (_, _) => const LiveTvPlayerScreen(
            channels: [GuideChannel(id: 'ard', name: 'Das Erste', rawData: {'Type': 'TvChannel'})],
            startIndex: 0,
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        routerConfig: router,
      ),
    );
    unawaited(router.push(Destinations.liveTvPlayer));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(manager.playedChannels, hasLength(1));
    expect(MediaStreamResolver.isLiveTvItem(manager.playedChannels.single), isTrue);
    return router;
  }

  // The test key maps have no physical key for Guide or Audio.
  Future<void> pressUnmapped(
    WidgetTester tester,
    LogicalKeyboardKey key,
  ) async {
    await tester.sendKeyEvent(key, physicalKey: PhysicalKeyboardKey.f12);
    await tester.pump();
  }

  String topLocation(GoRouter router) =>
      router.routerDelegate.currentConfiguration.matches.last.matchedLocation;

  testWidgets("Guide opens the full guide in the player's place", (
    tester,
  ) async {
    final router = await pumpRoutedPlayer(tester, Destinations.home);
    await pressUnmapped(tester, LogicalKeyboardKey.guide);
    await tester.pump(const Duration(milliseconds: 500));

    expect(topLocation(router), Destinations.liveTvGuide);
    router.pop();
    await tester.pump(const Duration(milliseconds: 500));
    expect(topLocation(router), Destinations.home);
  });

  testWidgets('Guide from a player the guide opened goes back to it', (
    tester,
  ) async {
    final router = await pumpRoutedPlayer(tester, Destinations.liveTvGuide);
    await pressUnmapped(tester, LogicalKeyboardKey.guide);
    await tester.pump(const Duration(milliseconds: 500));

    expect(topLocation(router), Destinations.liveTvGuide);
    expect(router.canPop(), isFalse);
  });

  testWidgets('Stop ends the stream and goes back to the guide', (
    tester,
  ) async {
    final router = await pumpRoutedPlayer(tester, Destinations.liveTvGuide);
    expect(topLocation(router), Destinations.liveTvPlayer);

    await pressUnmapped(tester, LogicalKeyboardKey.mediaStop);
    await tester.pump(const Duration(milliseconds: 500));

    expect(manager.stops, 1);
    expect(topLocation(router), Destinations.liveTvGuide);
  });

  testWidgets('Stop leaves even with the channel list open', (tester) async {
    final liveTv = GetIt.instance<MediaServerClient>().liveTvApi;
    when(
      () => liveTv.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
      ),
    ).thenAnswer(
      (_) async => const <String, dynamic>{
        'Items': [
          {'Id': 'ard', 'Name': 'Das Erste'},
        ],
      },
    );
    final router = await pumpRoutedPlayer(tester, Destinations.liveTvGuide);
    await press(tester, LogicalKeyboardKey.arrowUp);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(ChannelCarousel), findsOneWidget);

    await pressUnmapped(tester, LogicalKeyboardKey.mediaStop);
    await tester.pump(const Duration(milliseconds: 500));

    expect(manager.stops, 1);
    expect(topLocation(router), Destinations.liveTvGuide);
  });

  testWidgets('Audio with one track or none says so', (tester) async {
    await pumpPlayer(tester);
    await pressUnmapped(tester, LogicalKeyboardKey.mediaAudioTrack);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(l10n.noOtherAudioTracks), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Record with nothing airing says so', (tester) async {
    await pumpPlayer(tester);
    await pressUnmapped(tester, LogicalKeyboardKey.mediaRecord);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(l10n.noProgramData), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('failed favorite request leaves the channel unchanged', (
    tester,
  ) async {
    when(() => userLibrary.markFavorite('ard')).thenThrow(Exception('failed'));
    await pumpPlayer(tester);
    await tester.tap(find.byTooltip(l10n.favoriteChannel));
    await tester.pump();
    expect(find.byTooltip(l10n.favoriteChannel), findsOneWidget);
    expect(find.text(l10n.failedToUpdateFavoriteChannel), findsOneWidget);
  });

  testWidgets('a long window shows the rewind controls at live', (
    tester,
  ) async {
    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    manager.state.setPosition(twoHours);
    await pumpPlayer(tester);

    expect(find.byTooltip(l10n.playerTooltipSeekBack), findsOneWidget);
    expect(find.byTooltip(l10n.playerTooltipSeekForward), findsOneWidget);
    expect(find.byTooltip(l10n.liveTvJumpToLive), findsOneWidget);
    expect(find.text(l10n.liveBadge), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('presses add up into one seek back', (tester) async {
    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    manager.state.setPosition(twoHours);
    await pumpPlayer(tester);
    await hideControls(tester);

    await press(tester, LogicalKeyboardKey.arrowLeft);
    await press(tester, LogicalKeyboardKey.arrowLeft);
    expect(find.text('-0:20'), findsOneWidget);
    expect(manager.seeks, isEmpty);

    await tester.pump(const Duration(milliseconds: 700));
    expect(manager.seeks, [twoHours - const Duration(seconds: 20)]);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Jump to Live goes back to the edge and plays', (tester) async {
    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    manager.state.setPosition(const Duration(minutes: 30));
    await pumpPlayer(tester);
    await manager.pause();
    await tester.pump();

    await tester.tap(find.byTooltip(l10n.liveTvJumpToLive));
    await tester.pump();

    expect(manager.seeks, [twoHours]);
    expect(manager.resumes, isNotEmpty);
    expect(find.text(l10n.liveBadge), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a rewind never goes past the oldest kept moment', (
    tester,
  ) async {
    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    manager.state.setPosition(const Duration(seconds: 5));
    await pumpPlayer(tester);
    await hideControls(tester);

    await press(tester, LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 700));

    expect(manager.seeks, [Duration.zero]);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('set to seek with the controls up, a press first shows them', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.appleTvClickpadSeekMode,
      AppleTvClickpadSeekMode.controlsVisible,
    );
    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    manager.state.setPosition(twoHours);
    await pumpPlayer(tester);
    await hideControls(tester);

    await press(tester, LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 700));
    expect(manager.seeks, isEmpty);
    expect(find.byTooltip(l10n.liveTvJumpToLive), findsOneWidget);

    await press(tester, LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 700));
    expect(manager.seeks, [twoHours - const Duration(seconds: 10)]);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('set to seek only while paused, playback never seeks', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.appleTvClickpadSeekMode,
      AppleTvClickpadSeekMode.pausedOnly,
    );
    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    manager.state.setPosition(twoHours);
    manager.state.setPlaying(true);
    await pumpPlayer(tester);
    await hideControls(tester);

    await press(tester, LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 700));
    expect(manager.seeks, isEmpty);

    await manager.pause();
    await tester.pump();
    await press(tester, LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 700));
    expect(manager.seeks, [twoHours - const Duration(seconds: 10)]);

    // Resumed before the step lands, the next press drops it.
    await press(tester, LogicalKeyboardKey.arrowLeft);
    manager.state.setPlaying(true);
    await press(tester, LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 700));
    expect(manager.seeks, hasLength(1));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('once in the buttons, left and right move between them', (
    tester,
  ) async {
    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    manager.state.setPosition(twoHours);
    await pumpPlayer(tester);
    await hideControls(tester);

    await press(tester, LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 700));
    await press(tester, LogicalKeyboardKey.arrowDown);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'LiveTvPlayPause');

    await press(tester, LogicalKeyboardKey.arrowRight);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'LiveTvSkipForward',
    );
    expect(manager.seeks, hasLength(1));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the buttons join the row when the window turns up', (
    tester,
  ) async {
    await pumpPlayer(tester);
    expect(find.byTooltip(l10n.playerTooltipSeekBack), findsNothing);
    await press(tester, LogicalKeyboardKey.arrowDown);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'LiveTvPlayPause');

    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    manager.state.setPosition(twoHours);
    await tester.pump();
    expect(find.byTooltip(l10n.playerTooltipSeekBack), findsOneWidget);

    await press(tester, LogicalKeyboardKey.arrowRight);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'LiveTvSkipForward',
    );

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the remote rewind key steps back', (tester) async {
    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    manager.state.setPosition(twoHours);
    await pumpPlayer(tester);

    await press(tester, LogicalKeyboardKey.mediaRewind);
    await tester.pump(const Duration(milliseconds: 700));

    expect(manager.seeks, [twoHours - const Duration(seconds: 10)]);

    await tester.pumpWidget(const SizedBox());
  });

  // Issue #1880: the remote's play and pause buttons work on live channels.
  testWidgets('the remote play and pause buttons pause and resume', (
    tester,
  ) async {
    await pumpPlayer(tester);

    await press(tester, LogicalKeyboardKey.mediaPlayPause);
    expect(manager.state.isPlaying, isFalse);
    await press(tester, LogicalKeyboardKey.mediaPlayPause);
    expect(manager.state.isPlaying, isTrue);
    await press(tester, LogicalKeyboardKey.mediaPause);
    expect(manager.state.isPlaying, isFalse);
    await press(tester, LogicalKeyboardKey.mediaPlay);
    expect(manager.state.isPlaying, isTrue);

    await tester.pumpWidget(const SizedBox());
  });

  for (final window in [
    null,
    const LiveSeekWindow(start: Duration.zero, edge: Duration(seconds: 30)),
  ]) {
    testWidgets('no rewind without a window to rewind through ($window)', (
      tester,
    ) async {
      backend.window = window;
      await pumpPlayer(tester);

      expect(find.byTooltip(l10n.playerTooltipSeekBack), findsNothing);
      expect(find.byTooltip(l10n.liveTvJumpToLive), findsNothing);
      await hideControls(tester);
      await press(tester, LogicalKeyboardKey.arrowLeft);
      await tester.pump(const Duration(milliseconds: 700));
      expect(manager.seeks, isEmpty);

      await tester.pumpWidget(const SizedBox());
    });
  }

  // Issue #1921: Live TV on desktop gets a volume slider and mute button.
  group('volume', () {
    Slider slider(WidgetTester tester) =>
        tester.widget<Slider>(find.byType(Slider));

    testWidgets(
      'desktop starts at the saved level and keeps a new one',
      (tester) async {
        PlatformDetection.setTvMode(false);
        final prefs = GetIt.instance<UserPreferences>();
        await prefs.set(UserPreferences.playerVolume, 40.0);
        await pumpPlayer(tester);

        expect(backend.volumes, [40]);
        expect(slider(tester).value, 0.4);

        slider(tester).onChanged!(0.75);
        await tester.pump(const Duration(milliseconds: 500));
        expect(backend.volumes.last, 75);
        expect(prefs.get(UserPreferences.playerVolume), 75);

        manager.reportVolumeState(volume: 20, isMuted: false);
        await tester.pump();
        expect(slider(tester).value, 0.2);

        await tester.pumpWidget(const SizedBox());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
    );

    testWidgets(
      'desktop mute goes back to the level it left',
      (tester) async {
        PlatformDetection.setTvMode(false);
        await pumpPlayer(tester);
        slider(tester).onChanged!(0.6);
        await tester.pump();

        await tester.tap(find.byTooltip(l10n.mute));
        await tester.pump();
        expect(backend.volumes.last, 0);

        await tester.tap(find.byTooltip(l10n.unmute));
        await tester.pump();
        expect(backend.volumes.last, 60);

        await tester.pumpWidget(const SizedBox());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
    );

    testWidgets('TV leaves the volume to the remote', (tester) async {
      await pumpPlayer(tester);

      expect(find.byType(Slider), findsNothing);
      expect(find.byTooltip(l10n.mute), findsNothing);
      expect(backend.volumes, isEmpty);

      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('the fullscreen button follows the window and leaves on close', (
    tester,
  ) async {
    PlatformDetection.setTvMode(false);
    const window = MethodChannel('window_manager');
    var fullscreen = false;
    final changes = <bool>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(window, (
      call,
    ) async {
      switch (call.method) {
        case 'isFullScreen':
          return fullscreen;
        case 'isMaximized':
          return false;
        case 'setFullScreen':
          fullscreen = (call.arguments as Map)['isFullScreen'] as bool;
          changes.add(fullscreen);
      }
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        window,
        null,
      ),
    );

    await pumpPlayer(tester);
    expect(find.byTooltip(l10n.playerTooltipEnterFullscreen), findsOneWidget);

    // F11 is handled outside the player.
    fullscreen = true;
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      window.name,
      window.codec.encodeMethodCall(
        const MethodCall('onEvent', {'eventName': 'enter-full-screen'}),
      ),
      (_) {},
    );
    await tester.pump();
    await tester.tap(find.byTooltip(l10n.playerTooltipExitFullscreen));
    await tester.pump();
    expect(changes, [false]);

    await tester.tap(find.byTooltip(l10n.playerTooltipEnterFullscreen));
    await tester.pump();
    expect(changes, [false, true]);
    expect(find.byTooltip(l10n.playerTooltipExitFullscreen), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    expect(changes, [false, true, false]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
