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
import 'package:moonfin/ui/screens/livetv/live_tv_guide_screen.dart';
import 'package:moonfin/ui/screens/livetv/live_tv_player_screen.dart';
import 'package:moonfin/ui/screens/playback/appletv_livetv_player_host_screen.dart';
import 'package:moonfin/ui/screensaver/screensaver_controller.dart';
import 'package:moonfin/ui/widgets/live_tv/channel_carousel.dart';
import 'package:moonfin/ui/widgets/live_tv/channel_carousel_overlay.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:moonfin/util/system_ui.dart';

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
  final playedChannelIds = <String>[];
  final resumes = <bool>[];
  final bitrates = <int?>[];
  var stops = 0;
  String? failedChannel;
  Future<void>? nextTuneReady;
  Future<void>? nextTuneTeardown;
  Future<void>? stopTeardown;
  bool failNextStop = false;
  void Function()? onReadyPublished;
  bool fallbackOpensNewSession = false;
  bool failedBeforeReady = false;
  bool readyBeforeFailure = false;
  int _session = 0;
  int _requestRevision = 0;
  PlaybackBringupState _latest = const PlaybackBringupState.idle();
  final _bringup = StreamController<PlaybackBringupState>.broadcast();

  @override
  PlayerBackend? get backend => fakeBackend;

  @override
  PlaybackBringupState get bringupState => _latest;

  @override
  int get playbackSessionToken => _session;

  @override
  int get playbackRequestRevision => _requestRevision;

  void publishBringup(PlaybackBringupState state) {
    final token = state.sessionToken;
    if (token != null && token > _session) _session = token;
    _latest = state;
    _bringup.add(state);
  }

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
    final id = (items.first as AggregatedItem).id;
    playedChannelIds.add(id);
    _requestRevision++;
    final teardown = nextTuneTeardown;
    nextTuneTeardown = null;
    if (teardown != null) {
      publishBringup(
        PlaybackBringupState(
          phase: PlaybackBringupPhase.stoppingPrevious,
          itemId: id,
        ),
      );
      await teardown;
    }
    var session = ++_session;
    void publish(PlaybackBringupPhase phase) => publishBringup(
      PlaybackBringupState(phase: phase, sessionToken: session, itemId: id),
    );
    publish(PlaybackBringupPhase.opening);
    final ready = nextTuneReady;
    nextTuneReady = null;
    if (ready != null) await ready;
    if (failedBeforeReady) {
      failedBeforeReady = false;
      publish(PlaybackBringupPhase.failed);
    }
    if (fallbackOpensNewSession) {
      fallbackOpensNewSession = false;
      session = ++_session;
      publish(PlaybackBringupPhase.opening);
    }
    if (id != failedChannel || readyBeforeFailure) {
      publish(PlaybackBringupPhase.ready);
      onReadyPublished?.call();
    }
    if (id == failedChannel) publish(PlaybackBringupPhase.failed);
    state.setPlaying(id != failedChannel);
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
  Future<void> changeBitrate(int? mbps) async => bitrates.add(mbps);

  @override
  Future<void> stop({bool userInitiated = true}) async {
    stops++;
    _session++;
    await stopTeardown;
    if (failNextStop) {
      failNextStop = false;
      throw StateError('stop failed');
    }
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

  const ard = GuideChannel(id: 'ard', name: 'Das Erste', rawData: {});
  const zdf = GuideChannel(id: 'zdf', name: 'ZDF', rawData: {});

  Future<void> pumpPlayer(
    WidgetTester tester, {
    List<GuideChannel> channels = const [ard, zdf],
    GuideFilterChoice guideFilter = (GuideFilter.all, null),
    int startIndex = 0,
  }) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: LiveTvPlayerScreen(
          channels: channels,
          startIndex: startIndex,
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

  const sports = (GuideFilter.all, 'Sports');
  const news = (GuideFilter.all, 'News');

  Future<void> selectNewsGroup(WidgetTester tester) async {
    await tester.tap(
      find.descendant(
        of: find.byType(LiveTvGuideScreen),
        matching: find.byTooltip(l10n.filters),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<GuideFilterChoice>(news)));
    await tester.pumpAndSettle();
  }

  Future<void> openSportsGuide(WidgetTester tester) async {
    await tester.tap(find.byTooltip(l10n.guide));
    await tester.pumpAndSettle();
    final guide = tester.widget<LiveTvGuideScreen>(
      find.byType(LiveTvGuideScreen),
    );
    expect(guide.initialFilter, sports);
    await selectNewsGroup(tester);
  }

  void stubGuideGroups({List<Map<String, dynamic>>? carouselChannels}) {
    final client = GetIt.instance<MediaServerClient>();
    final api = _GroupedLiveTvApi();
    when(() => client.liveTvApi).thenReturn(api);
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup(
        {
          'ard': {'Sports'},
          'zdf': {'News'},
          'news24': {'News'},
        },
        channels: [
          {'Id': 'ard', 'Name': 'Das Erste', 'ChannelNumber': '1'},
          {'Id': 'zdf', 'Name': 'ZDF', 'ChannelNumber': '2'},
          {'Id': 'news24', 'Name': 'News 24', 'ChannelNumber': '3'},
        ],
      ),
    );
    if (carouselChannels != null) {
      when(() => api.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
      )).thenAnswer((_) async => {'Items': carouselChannels});
    }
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
    ).thenAnswer((_) async => const {'Items': []});
    when(api.getTimers).thenAnswer((_) async => const {});
  }

  testWidgets('carousel waits for a group tune and loads an uncached station', (
    tester,
  ) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
    stubGuideGroups(carouselChannels: const [
      {'Id': 'ard', 'Name': 'Das Erste', 'ChannelNumber': '1'},
      {'Id': 'zdf', 'Name': 'ZDF', 'ChannelNumber': '2'},
    ]);
    await pumpPlayer(tester, channels: const [ard, zdf], guideFilter: sports);
    await tester.pump(ChannelCarouselPrewarm.settleDelay);
    await openSportsGuide(tester);

    final ready = Completer<void>();
    manager.nextTuneReady = ready.future;
    await tester.tap(find.widgetWithText(EpgChannelCell, 'News 24'));
    await tester.pumpAndSettle();
    expect(manager.playedChannelIds, ['ard', 'news24']);
    expect(manager.bringupState.phase, PlaybackBringupPhase.opening);
    await press(tester, LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(find.byType(ChannelCarouselOverlay), findsNothing);

    ready.complete();
    await tester.pumpAndSettle();
    await press(tester, LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    final carousel = tester.widget<ChannelCarousel>(
      find.byType(ChannelCarousel),
    );
    expect(carousel.channels.map((card) => card.channelId), ['zdf', 'news24']);
    expect(carousel.channels[carousel.initialIndex].channelId, 'news24');
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('carousel-program-header')),
        matching: find.text('News 24'),
      ),
      findsOneWidget,
    );
    expect(carousel.channels.last.programLoading, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an open carousel follows a late successful group tune', (
    tester,
  ) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    addTearDown(
      () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
    );
    stubGuideGroups(
      carouselChannels: const [
        {'Id': 'ard', 'Name': 'Das Erste', 'ChannelNumber': '1'},
        {'Id': 'zdf', 'Name': 'ZDF', 'ChannelNumber': '2'},
      ],
    );
    await pumpPlayer(tester, channels: const [ard], guideFilter: sports);
    await openSportsGuide(tester);
    final ready = Completer<void>();
    manager.nextTuneReady = ready.future;
    await tester.tap(find.widgetWithText(EpgChannelCell, 'News 24'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 36));
    await tester.pumpAndSettle();
    await press(tester, LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    final strip = find.byType(ChannelCarousel);
    Iterable<String> lineup() => tester
        .widget<ChannelCarousel>(strip)
        .channels
        .map((card) => card.channelId);
    expect(lineup(), ['ard']);

    ready.complete();
    await tester.pumpAndSettle();
    expect(lineup(), ['zdf', 'news24']);
    await press(tester, LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(strip, findsNothing);
    expect(manager.playedChannelIds, ['ard', 'news24']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('carousel centers on the last station after a failed group tune', (
    tester,
  ) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
    const news24 = GuideChannel(id: 'news24', name: 'News 24', rawData: {});
    stubGuideGroups(carouselChannels: const [
      {'Id': 'ard', 'Name': 'Das Erste', 'ChannelNumber': '1'},
      {'Id': 'news24', 'Name': 'News 24', 'ChannelNumber': '3'},
    ]);
    await pumpPlayer(tester, channels: const [ard, news24], startIndex: 1);
    await tester.tap(find.byTooltip(l10n.guide));
    await tester.pumpAndSettle();
    await selectNewsGroup(tester);
    manager.failedChannel = 'zdf';
    await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
    await tester.pumpAndSettle();
    expect(manager.playedChannelIds, ['news24', 'zdf']);
    expect(manager.bringupState.phase, PlaybackBringupPhase.failed);

    await press(tester, LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    final carousel = tester.widget<ChannelCarousel>(find.byType(ChannelCarousel));
    expect(carousel.channels.map((card) => card.channelId), ['ard', 'news24']);
    expect(carousel.channels[carousel.initialIndex].channelId, 'news24');
    manager.failedChannel = 'news24';
    await press(tester, LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(manager.playedChannelIds, ['news24', 'zdf', 'news24']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('named group carousel follows the supplied surfing order', (tester) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
    const news24 = GuideChannel(id: 'news24', name: 'News 24', rawData: {});
    stubGuideGroups(carouselChannels: const [
      {'Id': 'zdf', 'Name': 'ZDF', 'ChannelNumber': '2'},
      {'Id': 'news24', 'Name': 'News 24', 'ChannelNumber': '3'},
    ]);
    await pumpPlayer(tester, channels: const [news24, zdf], guideFilter: news);
    await tester.pump(ChannelCarouselPrewarm.settleDelay);
    await press(tester, LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();

    final carousel = tester.widget<ChannelCarousel>(find.byType(ChannelCarousel));
    expect(carousel.channels.map((card) => card.channelId), ['news24', 'zdf']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('selecting the old station retunes it when another request owns playback', (tester) async {
    stubGuideGroups();
    await pumpPlayer(tester, channels: const [ard], guideFilter: sports);
    await tester.tap(find.byTooltip(l10n.guide));
    await tester.pumpAndSettle();
    await manager.playItems([
      AggregatedItem(id: 'other', serverId: 'test', rawData: {}),
    ]);
    await tester.pump();
    await tester.tap(find.byWidgetPredicate(
      (widget) => widget is GestureDetector && widget.key == const ValueKey('ard'),
    ));
    await tester.pumpAndSettle();

    expect(manager.playedChannelIds, ['ard', 'other', 'ard']);
    await tester.pumpWidget(const SizedBox());
  });

  for (final newSession in [false, true]) {
    testWidgets('carousel stays on a successful startup fallback (new session: $newSession)', (
      tester,
    ) async {
      PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
      addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
      await pumpPlayer(tester, channels: const [ard, zdf]);
      await press(tester, LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.arrowRight);
      manager.failedBeforeReady = true;
      manager.fallbackOpensNewSession = newSession;
      await press(tester, LogicalKeyboardKey.select);
      await tester.pumpAndSettle();

      expect(manager.playedChannelIds, ['ard', 'zdf']);
      expect(find.byType(ChannelCarousel), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('recovering from a failed carousel tune clears stale programme metadata', (tester) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
    stubGuideGroups();
    final api = GetIt.instance<MediaServerClient>().liveTvApi;
    const news24 = GuideChannel(id: 'news24', name: 'News 24', rawData: {});
    const rows = [
      {'Id': 'ard', 'Name': 'Das Erste', 'ChannelNumber': '1'},
      {'Id': 'zdf', 'Name': 'ZDF', 'ChannelNumber': '2'},
      {'Id': 'news24', 'Name': 'News 24', 'ChannelNumber': '3'},
    ];
    when(() => (api as ChannelGroupApi).getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({
        'ard': {'Sports'}, 'zdf': {'News'}, 'news24': {'News', 'Sports'},
      }, channels: rows),
    );
    when(() => api.getChannels(
      sortBy: any(named: 'sortBy'),
      sortOrder: any(named: 'sortOrder'),
      fields: any(named: 'fields'),
      enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
      userId: any(named: 'userId'),
    )).thenAnswer((_) async => const {'Items': rows});
    final resumedProgramme = Completer<void>();
    var holdRestoredProgramme = false;
    var requestedFailedProgramme = false;
    when(() => api.getGuide(
      fields: 'Overview',
      enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
      channelIds: any(named: 'channelIds'),
      startDate: any(named: 'startDate'),
      endDate: any(named: 'endDate'),
      userId: any(named: 'userId'),
    )).thenAnswer((call) async {
      final id = (call.namedArguments[#channelIds] as List<String>).single;
      if (id == 'zdf') requestedFailedProgramme = true;
      if (id == 'ard' && holdRestoredProgramme) await resumedProgramme.future;
      final time = DateTime.now();
      return {'Items': [{
        'Id': 'programme-$id',
        'ChannelId': id,
        'Name': 'programme for $id',
        'StartDate': time.subtract(const Duration(minutes: 1)).toIso8601String(),
        'EndDate': time.add(const Duration(hours: 1)).toIso8601String(),
      }]};
    });
    await pumpPlayer(tester, channels: const [ard, news24], guideFilter: sports);
    await openSportsGuide(tester);
    manager.failedChannel = 'zdf';
    await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
    await tester.pumpAndSettle();
    expect(manager.playedChannelIds, ['ard', 'zdf']);
    await tester.pump(const Duration(minutes: 1, seconds: 1));
    await tester.pumpAndSettle();
    expect(requestedFailedProgramme, isTrue);

    manager.failedChannel = 'news24';
    holdRestoredProgramme = true;
    await press(tester, LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(find.byType(ChannelCarousel), findsOneWidget);
    await press(tester, LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    await press(tester, LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(manager.playedChannelIds, ['ard', 'zdf', 'news24', 'ard']);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ChannelCarousel), findsNothing);
    await press(tester, LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(find.text('Das Erste'), findsWidgets);
    expect(find.text('programme for zdf'), findsNothing);
    resumedProgramme.complete();
    await tester.pumpAndSettle();
  });

  for (final attempt in [
    'success',
    'failure',
    'retry',
    'late ready',
    'replacement ready',
    'ready before failure',
  ]) {
    testWidgets(
      'in-player group changes the lineup after a successful tune ($attempt)',
      (tester) async {
        PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
        addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
        stubGuideGroups();
        await pumpPlayer(tester, channels: const [ard], guideFilter: sports);
        if (attempt != 'success') manager.failedChannel = zdf.id;
        manager.readyBeforeFailure = attempt == 'ready before failure';

        final guide = find.byType(LiveTvGuideScreen);
        await openSportsGuide(tester);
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
        String currentChannel() =>
            prefs.get(UserPreferences.liveTvLastChannelId);
        expect(currentChannel(), attempt == 'success' ? 'zdf' : 'ard');
        if (attempt == 'failure') {
          await tester.tap(find.byTooltip(l10n.favoriteChannel));
          await tester.pump();
          await tester.tap(find.byTooltip(l10n.unfavoriteChannel));
          await tester.pump();
          verify(() => userLibrary.markFavorite('zdf')).called(1);
          verify(() => userLibrary.unmarkFavorite('zdf')).called(1);
        }
        if (attempt == 'late ready') {
          final token = manager.bringupState.sessionToken!;
          final ready = PlaybackBringupState(
            phase: PlaybackBringupPhase.ready,
            sessionToken: token,
            itemId: 'zdf',
          );
          // Deliver a queued event while the manager's latest state is failed.
          manager._bringup.add(ready);
          await tester.pump();
          expect(currentChannel(), 'ard');
          manager.publishBringup(
            PlaybackBringupState(
              phase: PlaybackBringupPhase.ready,
              sessionToken: token - 1,
              itemId: 'zdf',
            ),
          );
          await tester.pump();
          expect(currentChannel(), 'ard');
          manager.publishBringup(ready);
          manager.publishBringup(PlaybackBringupState(
            phase: PlaybackBringupPhase.failed,
            sessionToken: token,
            itemId: 'zdf',
          ));
          manager.publishBringup(ready);
          await tester.pump();
          expect(currentChannel(), 'zdf');
          expect(find.text(l10n.retry), findsNothing);
        }
        if (attempt == 'retry') {
          manager.failedChannel = null;
          await tester.tap(find.text(l10n.retry));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
        }
        if (attempt == 'replacement ready') {
          manager.failedChannel = null;
          await manager.playItems([
            AggregatedItem(id: 'zdf', serverId: 'test', rawData: {}),
          ]);
          await tester.pump();
          expect(currentChannel(), 'ard');
        }
        final keptSports =
            attempt == 'failure' ||
            attempt == 'ready before failure' ||
            attempt == 'replacement ready';
        await press(tester, LogicalKeyboardKey.channelUp);
        expect(manager.playedChannelIds, [
          'ard',
          'zdf',
          if (attempt == 'retry' || attempt == 'replacement ready') 'zdf',
          keptSports ? 'ard' : 'news24',
        ]);
        await tester.tap(find.byTooltip(l10n.guide));
        await tester.pump();
        expect(
          tester.widget<LiveTvGuideScreen>(guide).initialFilter,
          keptSports ? sports : news,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  const nativeControl = MethodChannel('moonfin/native_apple_player_control');
  const nativeEvents = MethodChannel('moonfin/native_apple_player_events');

  Future<void> sendNativeAction(
    WidgetTester tester,
    Map<String, Object> action,
  ) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      nativeEvents.name,
      const StandardMethodCodec().encodeSuccessEnvelope(action),
      (_) {},
    );
    await tester.pump();
  }

  void stubNativeBackend(
    WidgetTester tester,
    void Function(MethodCall) onControl,
  ) {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeEvents, (_) async => null);
    messenger.setMockMethodCallHandler(nativeControl, (call) async {
      onControl(call);
      return null;
    });
    final native = NativeApplePlayerBackend(GetIt.instance<UserPreferences>());
    GetIt.instance.registerSingleton<NativeApplePlayerBackend>(native);
    addTearDown(() {
      native.dispose();
      messenger.setMockMethodCallHandler(nativeEvents, null);
      messenger.setMockMethodCallHandler(nativeControl, null);
    });
  }

  Future<void> pumpNativePlayer(
    WidgetTester tester,
    void Function(MethodCall) onControl, {
    GuideFilterChoice guideFilter = sports,
    List<GuideChannel> channels = const [ard],
    List<Map<String, dynamic>>? carouselChannels,
    bool presented = true,
  }) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    addTearDown(
      () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
    );
    stubGuideGroups(carouselChannels: carouselChannels);
    stubNativeBackend(tester, onControl);
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: AppleTvLiveTvPlayerHostScreen(
          channels: channels,
          startIndex: 0,
          guideFilter: guideFilter,
        ),
      ),
    );
    await tester.pump();
    if (presented) await sendNativeAction(tester, {'event': 'presented'});
  }

  for (final action in ['Retry', 'Close', 'native presentation']) {
    testWidgets('initial Apple TV timeout keeps Retry reachable ($action)', (tester) async {
      final firstTune = Completer<void>();
      manager.nextTuneReady = firstTune.future;
      final messages = <Map>[];
      await pumpNativePlayer(tester, (call) {
        if (call.method == 'showMessage') messages.add(call.arguments as Map);
      }, presented: false);
      final token = manager.bringupState.sessionToken;
      await tester.pump(const Duration(seconds: 36));
      await tester.pump();
      expect(find.text(l10n.retry), findsOneWidget);
      expect(messages, isEmpty);
      String? focusedAction() =>
          (FocusManager.instance.primaryFocus?.context
                  ?.findAncestorWidgetOfExactType<TextButton>()?.child as Text?)
              ?.data;
      expect(focusedAction(), l10n.retry);
      await press(tester, LogicalKeyboardKey.arrowLeft);
      expect(focusedAction(), l10n.close);

      if (action == 'native presentation') {
        await sendNativeAction(tester, {'event': 'presented'});
        manager.publishBringup(PlaybackBringupState(
          phase: PlaybackBringupPhase.failed,
          sessionToken: token,
          itemId: 'ard',
        ));
        await tester.pump();
        expect(messages.single['actionLabel'], l10n.retry);
        expect(messages.single['closeLabel'], l10n.close);
        await sendNativeAction(tester, {'event': 'messageAction'});
      } else {
        if (action == 'Retry') {
          await press(tester, LogicalKeyboardKey.arrowRight);
          expect(focusedAction(), l10n.retry);
        }
        await press(tester, LogicalKeyboardKey.select);
      }
      await tester.pumpAndSettle();
      expect(find.text(l10n.retry), findsNothing);
      expect(manager.playedChannelIds, ['ard', if (action != 'Close') 'ard']);
      await tester.pumpWidget(const SizedBox());
      firstTune.complete();
    });
  }

  testWidgets('native carousel keeps named group order when a favorite changes', (tester) async {
    const news24 = GuideChannel(id: 'news24', name: 'News 24', rawData: {});
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvChannelSortBy,
      ChannelSortBy.favoritesFirst,
    );
    var cards = <Map>[];
    await pumpNativePlayer(tester, (call) {
      if (call.method == 'setUiMetadata') {
        cards = ((call.arguments as Map)['channelList'] as List).cast<Map>();
      }
    }, channels: const [news24, zdf], guideFilter: news);
    expect(cards.map((card) => card['id']), ['news24', 'zdf']);

    userDataSync.publish('zdf', {'IsFavorite': true});
    await tester.pumpAndSettle();

    expect(cards.map((card) => card['id']), ['news24', 'zdf']);
    expect(cards.last['isFavorite'], isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  for (final native in [false, true]) {
    for (final late in [false, true]) {
      testWidgets('Guide ignores a ready event during stop (native: $native, late: $late)', (
        tester,
      ) async {
        if (native) {
          await pumpNativePlayer(tester, (_) {});
        } else {
          PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
          addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
          stubGuideGroups();
          await pumpPlayer(tester, channels: const [ard], guideFilter: sports);
        }
        final play = Completer<void>();
        manager.nextTuneReady = play.future;
        if (native) {
          await sendNativeAction(tester, {'event': 'openGuide'});
          await tester.pumpAndSettle();
          await selectNewsGroup(tester);
        } else {
          await openSportsGuide(tester);
        }
        await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
        await tester.pump();
        expect(manager.bringupState.phase, PlaybackBringupPhase.opening);
        if (late) await tester.pump(const Duration(seconds: 36));

        final teardown = Completer<void>();
        manager.stopTeardown = teardown.future;
        late Future<void> stopped;
        manager.onReadyPublished = () => stopped = manager.stop(userInitiated: false);
        play.complete();
        await tester.pumpAndSettle();
        expect(
          GetIt.instance<UserPreferences>().get(UserPreferences.liveTvLastChannelId),
          'ard',
        );

        await tester.pumpWidget(const SizedBox());
        teardown.complete();
        await stopped;
      });
    }
  }

  testWidgets('native category Guide shows the playing programme', (
    tester,
  ) async {
    await pumpNativePlayer(
      tester,
      (_) {},
      guideFilter: (GuideFilter.sports, null),
      carouselChannels: const [
        {'Id': 'ard', 'Name': 'Das Erste'},
      ],
    );
    final api = GetIt.instance<MediaServerClient>().liveTvApi;
    final now = DateTime.now();
    var requestedSports = false;
    when(
      () => api.getGuide(
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        channelIds: any(named: 'channelIds'),
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        isSports: any(named: 'isSports'),
        userId: any(named: 'userId'),
      ),
    ).thenAnswer((call) async {
      if (call.namedArguments[#isSports] == true) {
        requestedSports = true;
        return {'Items': []};
      }
      return {
        'Items': [
          {
            'Id': 'local-news',
            'ChannelId': 'ard',
            'Name': 'Local News',
            'StartDate': now
                .subtract(const Duration(minutes: 10))
                .toIso8601String(),
            'EndDate': now.add(const Duration(minutes: 20)).toIso8601String(),
          },
        ],
      };
    });
    await tester.pump(ChannelCarouselPrewarm.settleDelay);
    await tester.pump(const Duration(seconds: 1));
    await sendNativeAction(tester, {'event': 'openGuide'});
    await tester.pumpAndSettle();
    final guide = tester.widget<LiveTvGuideScreen>(
      find.byType(LiveTvGuideScreen),
    );
    expect(requestedSports, isTrue);
    expect(guide.currentProgram?.name, 'Local News');
    expect(find.text('Local News'), findsNWidgets(2));
    await tester.pumpWidget(const SizedBox());
  });

  for (final newSession in [false, true]) {
    testWidgets(
      'native in-player Guide commits the group after a startup fallback (new session: $newSession)',
      (tester) async {
        var metadata = <dynamic, dynamic>{};
        await pumpNativePlayer(tester, (call) {
          if (call.method == 'setUiMetadata') metadata = call.arguments as Map;
        });
        await sendNativeAction(tester, {'event': 'openGuide'});
        await tester.pumpAndSettle();
        final guide = find.byType(LiveTvGuideScreen);
        expect(tester.widget<LiveTvGuideScreen>(guide).initialFilter, sports);
        await selectNewsGroup(tester);
        expect(manager.playedChannelIds, ['ard']);
        final ready = Completer<void>();
        manager.nextTuneReady = ready.future;
        await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
        await tester.pump();
        manager.publishBringup(
          PlaybackBringupState(
            phase: PlaybackBringupPhase.failed,
            itemId: 'zdf',
            sessionToken: manager.bringupState.sessionToken,
          ),
        );
        await tester.pump();
        manager.fallbackOpensNewSession = newSession;
        ready.complete();
        await tester.pumpAndSettle();
        expect(manager.playedChannelIds, ['ard', 'zdf']);
        expect(
          (metadata['channelList'] as List).cast<Map>().map(
            (card) => card['id'],
          ),
          ['zdf', 'news24'],
        );
        await sendNativeAction(tester, {
          'event': 'selectChannel',
          'channelId': 'news24',
        });
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpAndSettle();
        expect(manager.playedChannelIds, ['ard', 'zdf', 'news24']);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  for (final readyBeforeFailure in [false, true]) {
    testWidgets('native Guide keeps the active group after a failed tune (saw Ready: $readyBeforeFailure)', (
      tester,
    ) async {
      var metadata = <dynamic, dynamic>{};
      await pumpNativePlayer(tester, (call) {
        if (call.method == 'setUiMetadata') metadata = call.arguments as Map;
      });
      final prefs = GetIt.instance<UserPreferences>();
      Iterable<Object?> lineup() =>
          (metadata['channelList'] as List).cast<Map>().map((card) => card['id']);

      manager.failedChannel = zdf.id;
      manager.readyBeforeFailure = readyBeforeFailure;
      await sendNativeAction(tester, {'event': 'openGuide'});
      await tester.pumpAndSettle();
      await selectNewsGroup(tester);
      await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
      await tester.pumpAndSettle();

      expect(manager.playedChannelIds, ['ard', 'zdf']);
      expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
      expect(lineup(), ['ard']);
      expect(prefs.get(UserPreferences.liveTvLastChannelId), 'ard');

      manager.failedChannel = null;
      await sendNativeAction(tester, {'event': 'messageAction'});
      await tester.pumpAndSettle();

      expect(manager.playedChannelIds, ['ard', 'zdf', 'zdf']);
      expect(lineup(), ['zdf', 'news24']);
      expect(prefs.get(UserPreferences.liveTvLastChannelId), 'zdf');
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('Channel Up skips a failed Guide station in the active lineup', (tester) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
    stubGuideGroups();
    final api = GetIt.instance<MediaServerClient>().liveTvApi as _GroupedLiveTvApi;
    when(() => api.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup(
        {'ard': {'Sports'}, 'zdf': {'News'}},
        channels: [
          {'Id': 'ard', 'Name': 'Das Erste', 'ChannelNumber': '1'},
          {'Id': 'zdf', 'Name': 'ZDF', 'ChannelNumber': '2'},
        ],
      ),
    );
    await pumpPlayer(tester);
    manager.failedChannel = 'zdf';
    await tester.tap(find.byTooltip(l10n.guide));
    await tester.pumpAndSettle();
    await selectNewsGroup(tester);
    await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
    await tester.pumpAndSettle();
    expect(manager.bringupState.phase, PlaybackBringupPhase.failed);

    await press(tester, LogicalKeyboardKey.channelUp);
    await tester.pumpAndSettle();

    expect(manager.playedChannelIds, ['ard', 'zdf', 'ard']);
    await tester.pumpWidget(const SizedBox());
  });

  for (final single in [false, true]) {
    testWidgets('native Guide failure can step within the old lineup (one station: $single)', (
      tester,
    ) async {
      const news24 = GuideChannel(id: 'news24', name: 'News 24', rawData: {});
      var cards = <Map>[];
      await pumpNativePlayer(
        tester,
        (call) {
          if (call.method != 'setUiMetadata') return;
          cards = ((call.arguments as Map)['channelList'] as List).cast<Map>();
        },
        channels: single ? const [ard] : const [ard, zdf, news24],
      );
      manager.failedChannel = zdf.id;
      await sendNativeAction(tester, {'event': 'openGuide'});
      await tester.pumpAndSettle();
      await selectNewsGroup(tester);
      await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
      await tester.pumpAndSettle();

      expect(cards.map((card) => card['id']), single ? ['ard'] : ['ard', 'zdf', 'news24']);
      expect(cards.singleWhere((card) => card['selected'] == true)['id'], 'ard');
      expect(cards.singleWhere((card) => card['stepOrigin'] == true)['id'], single ? 'ard' : 'zdf');
      final target = single ? ard : news24;
      await sendNativeAction(tester, {
        'event': 'selectChannel',
        'channelId': target.id,
      });
      await tester.pump(const Duration(milliseconds: 350));
      expect(manager.playedChannelIds, ['ard', 'zdf', target.id]);
      expect(cards.singleWhere((card) => card['selected'] == true)['id'], target.id);
      expect(cards.any((card) => card['stepOrigin'] == true), isFalse);
      await tester.pumpWidget(const SizedBox());
    });
  }

  for (final outcome in [
    'same session',
    'automatic fallback',
    'intermediate failure',
    'queued failure',
    'unrelated tune',
    'queued Flutter message',
  ]) {
    testWidgets('native Guide adopts only its own late tune ($outcome)', (tester) async {
      var metadata = <dynamic, dynamic>{};
      final messages = <Object?>[];
      final dismissals = <Object?>[];
      await pumpNativePlayer(tester, (call) {
        if (call.method == 'setUiMetadata') metadata = call.arguments as Map;
        if (call.method == 'showMessage') {
          messages.add((call.arguments as Map)['messageId']);
        }
        if (call.method == 'dismissMessage') {
          dismissals.add((call.arguments as Map)['messageId']);
        }
      });
      final prefs = GetIt.instance<UserPreferences>();
      final ready = Completer<void>();
      manager.nextTuneReady = ready.future;
      await sendNativeAction(tester, {'event': 'openGuide'});
      await tester.pumpAndSettle();
      await selectNewsGroup(tester);
      await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
      await tester.pump();
      expect(manager.playedChannelIds, ['ard', 'zdf']);
      expect(manager.bringupState.phase, PlaybackBringupPhase.opening);
      final token = manager.bringupState.sessionToken!;
      final request = manager.playbackRequestRevision;
      final queuedMessage = outcome == 'queued Flutter message';
      final messenger = ScaffoldMessenger.of(tester.element(find.byType(AppleTvLiveTvPlayerHostScreen)));
      if (queuedMessage) {
        await GetIt.instance<NativeApplePlayerBackend>().suspendPlayer();
        messenger.showSnackBar(const SnackBar(content: Text('Other message'), duration: Duration(minutes: 1)));
        await tester.pumpAndSettle();
      }
      await tester.pump(const Duration(seconds: 36));
      await tester.pump();
      expect(messages, queuedMessage ? isEmpty : [request]);
      if (queuedMessage) {
        String? focusedAction() =>
            (FocusManager.instance.primaryFocus?.context
                    ?.findAncestorWidgetOfExactType<TextButton>()
                    ?.child as Text?)
                ?.data;
        expect(focusedAction(), l10n.retry);
        await press(tester, LogicalKeyboardKey.arrowLeft);
        expect(focusedAction(), l10n.close);
        await press(tester, LogicalKeyboardKey.arrowRight);
        expect(focusedAction(), l10n.retry);
      }

      manager.publishBringup(PlaybackBringupState(
        phase: PlaybackBringupPhase.ready,
        sessionToken: token - 1,
        itemId: 'zdf',
      ));
      await tester.pump();
      expect(prefs.get(UserPreferences.liveTvLastChannelId), 'ard');
      expect(dismissals, isEmpty);

      switch (outcome) {
        case 'same session':
        case 'queued Flutter message':
          ready.complete();
        case 'automatic fallback':
          for (final phase in [PlaybackBringupPhase.resolving, PlaybackBringupPhase.ready]) {
            manager.publishBringup(PlaybackBringupState(
              phase: phase,
              sessionToken: token + 1,
              itemId: 'zdf',
            ));
            await tester.pump();
          }
        case 'intermediate failure':
          manager.publishBringup(PlaybackBringupState(
            phase: PlaybackBringupPhase.failed,
            sessionToken: token,
            itemId: 'zdf',
          ));
          await tester.pump();
          expect(prefs.get(UserPreferences.liveTvLastChannelId), 'ard');
          expect(dismissals, isEmpty);
          ready.complete();
        case 'queued failure':
          for (final (phase, session) in [
            (PlaybackBringupPhase.ready, token),
            (PlaybackBringupPhase.failed, token),
            (PlaybackBringupPhase.ready, token + 1),
          ]) {
            manager.publishBringup(PlaybackBringupState(
              phase: phase,
              sessionToken: session,
              itemId: 'zdf',
            ));
          }
        case 'unrelated tune':
          await manager.playItems([
            AggregatedItem(id: 'zdf', serverId: 'test', rawData: {}),
          ]);
      }
      await tester.pumpAndSettle();
      if (queuedMessage) {
        expect(tester.takeException(), isNull);
        expect(find.text('Other message'), findsOneWidget);
        expect(find.text(l10n.retry), findsNothing);
        messenger.hideCurrentSnackBar();
        for (var frame = 0; frame < 40; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect(find.text(l10n.retry), findsNothing);
        }
        expect(find.text(l10n.retry), findsNothing);
      }
      final matched = outcome != 'unrelated tune';
      expect(
        (metadata['channelList'] as List).cast<Map>().map((card) => card['id']),
        matched ? ['zdf', 'news24'] : ['ard'],
      );
      expect(prefs.get(UserPreferences.liveTvLastChannelId), matched ? 'zdf' : 'ard');
      expect(dismissals, matched && !queuedMessage ? [request] : isEmpty);
      expect(messages, queuedMessage ? isEmpty : [request]);
      if (matched) {
        await sendNativeAction(tester, {'event': 'messageAction'});
        expect(manager.playedChannelIds, ['ard', 'zdf']);
      }
      await tester.pumpWidget(const SizedBox());
      if (!ready.isCompleted) ready.complete();
    });
  }

  testWidgets('native Guide recovers after timeout before a session opens', (
    tester,
  ) async {
    var metadata = <dynamic, dynamic>{};
    final messages = <Object?>[];
    final dismissals = <Object?>[];
    await pumpNativePlayer(tester, (call) {
      if (call.method == 'setUiMetadata') metadata = call.arguments as Map;
      if (call.method == 'showMessage') {
        messages.add((call.arguments as Map)['messageId']);
      }
      if (call.method == 'dismissMessage') {
        dismissals.add((call.arguments as Map)['messageId']);
      }
    });
    final previousToken = manager.bringupState.sessionToken;
    final teardown = Completer<void>();
    manager.nextTuneTeardown = teardown.future;
    await sendNativeAction(tester, {'event': 'openGuide'});
    await tester.pumpAndSettle();
    await selectNewsGroup(tester);
    await tester.tap(find.widgetWithText(EpgChannelCell, 'ZDF'));
    await tester.pump();
    expect(manager.bringupState.phase, PlaybackBringupPhase.stoppingPrevious);
    await tester.pump(const Duration(seconds: 36));
    await tester.pump();
    final prefs = GetIt.instance<UserPreferences>();
    expect(prefs.get(UserPreferences.liveTvLastChannelId), 'ard');
    manager.publishBringup(
      PlaybackBringupState(
        phase: PlaybackBringupPhase.ready,
        itemId: 'zdf',
        sessionToken: previousToken,
      ),
    );
    await tester.pump();
    expect(prefs.get(UserPreferences.liveTvLastChannelId), 'ard');
    expect(dismissals, isEmpty);

    teardown.complete();
    await tester.pumpAndSettle();
    expect(prefs.get(UserPreferences.liveTvLastChannelId), 'zdf');
    expect(
      (metadata['channelList'] as List).cast<Map>().map((card) => card['id']),
      ['zdf', 'news24'],
    );
    expect(messages.single, isA<int>());
    expect(dismissals, messages);
    await sendNativeAction(tester, {'event': 'messageAction'});
    expect(manager.playedChannelIds, ['ard', 'zdf']);
    await tester.pumpWidget(const SizedBox());
  });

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
  Future<GoRouter> pumpRoutedPlayer(
    WidgetTester tester,
    String from, {
    List<GuideChannel> channels = const [ard],
    ValueChanged<String?>? onReturn,
    bool native = false,
  }) async {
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
        for (final path in [
          Destinations.home,
          Destinations.liveTvGuide,
          Destinations.liveTvRecordings,
        ])
          GoRoute(path: path, builder: (_, _) => Text('page $path')),
        GoRoute(
          path: Destinations.liveTvPlayer,
          builder: (_, _) => native
              ? AppleTvLiveTvPlayerHostScreen(channels: channels, startIndex: 0)
              : LiveTvPlayerScreen(channels: channels, startIndex: 0),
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
    unawaited(router.push<String>(Destinations.liveTvPlayer).then((id) {
      onReturn?.call(id);
    }));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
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
    final returned = <String?>[];
    final router = await pumpRoutedPlayer(
      tester,
      Destinations.liveTvGuide,
      channels: const [ard, zdf],
      onReturn: returned.add,
    );
    expect(topLocation(router), Destinations.liveTvPlayer);

    final teardown = Completer<void>();
    manager.stopTeardown = teardown.future;
    await pressUnmapped(tester, LogicalKeyboardKey.mediaStop);
    await tester.tap(find.byTooltip(l10n.bitrate));
    await press(tester, LogicalKeyboardKey.channelUp);
    await tester.tap(find.byTooltip(l10n.guide));
    await tester.pump();
    final openedGuide = find.byType(LiveTvGuideScreen).evaluate().isNotEmpty;
    final coveringDialog = showDialog<int>(
      context: tester.element(find.byType(LiveTvPlayerScreen)),
      builder: (_) => const AlertDialog(content: Text('Other dialog')),
    );
    await tester.pump(const Duration(milliseconds: 300));
    teardown.complete();
    await tester.pump(const Duration(milliseconds: 500));

    expect(manager.stops, 1);
    expect(manager.playedChannelIds, ['ard']);
    expect(openedGuide, isFalse);
    final dialog = find.text('Other dialog');
    expect(dialog, findsOneWidget);
    expect(returned, isEmpty);
    Navigator.of(tester.element(dialog)).pop(1);
    await tester.pumpAndSettle();
    expect(await coveringDialog, 1);
    expect(topLocation(router), Destinations.liveTvGuide);
    expect(returned, ['ard']);
  });

  for (final native in [false, true]) {
    for (final outcome in [
      'ready', 'failed', 'ready then failed', 'late ready',
      if (!native) ...['replaced after ready', 'replaced after failure'],
    ]) {
      testWidgets(
        'Back reports the current tune result (native: $native, $outcome)',
        (tester) async {
          final failed = outcome == 'failed' ||
              outcome == 'ready then failed' ||
              outcome == 'replaced after failure';
          final replaced = outcome.startsWith('replaced');
          final late = outcome == 'late ready';
          if (native) stubNativeBackend(tester, (_) {});
          final returned = <String?>[];
          final router = await pumpRoutedPlayer(
            tester,
            Destinations.liveTvGuide,
            channels: const [ard, zdf],
            onReturn: returned.add,
            native: native,
          );
          if (failed) {
            manager.failedChannel = 'zdf';
            manager.readyBeforeFailure = outcome == 'ready then failed';
          }
          final ready = Completer<void>();
          if (late) manager.nextTuneReady = ready.future;
          if (native) {
            await sendNativeAction(tester, {'event': 'presented'});
            await sendNativeAction(tester, {
              'event': 'selectChannel',
              'channelId': 'zdf',
            });
          } else {
            await press(tester, LogicalKeyboardKey.channelUp);
          }
          if (late) {
            manager.state.setPlaying(true);
            await tester.pump();
            await tester.pump(const Duration(seconds: 36));
            await tester.pump();
            if (!native) expect(find.text(l10n.retry), findsOneWidget);
            ready.complete();
          }
          await tester.pumpAndSettle();
          if (!native && late) expect(find.text(l10n.retry), findsNothing);
          expect(manager.playedChannelIds, ['ard', 'zdf']);
          expect(
            manager.bringupState.phase,
            failed ? PlaybackBringupPhase.failed : PlaybackBringupPhase.ready,
          );
          if (replaced) {
            await manager.playItems([
              AggregatedItem(id: 'new', serverId: 'test', rawData: {}),
            ]);
            await tester.pumpAndSettle();
            if (failed) expect(find.text(l10n.retry), findsOneWidget);
          }

          if (native) {
            await sendNativeAction(tester, {'event': 'userExited'});
          } else {
            await tester.binding.handlePopRoute();
            await tester.pumpAndSettle();
            if (topLocation(router) == Destinations.liveTvPlayer) {
              await tester.binding.handlePopRoute();
            }
          }
          await tester.pumpAndSettle();
          expect(topLocation(router), Destinations.liveTvGuide);
          expect(returned, [failed || replaced ? null : 'zdf']);
        },
      );
    }
  }

  testWidgets('a bitrate selection is ignored while the player is leaving', (tester) async {
    final router = await pumpRoutedPlayer(tester, Destinations.liveTvGuide);
    await tester.tap(find.byTooltip(l10n.guide));
    await tester.pumpAndSettle();
    final guide = tester.widget<LiveTvGuideScreen>(find.byType(LiveTvGuideScreen));
    guide.onClose!();
    await tester.pumpAndSettle();
    await press(tester, LogicalKeyboardKey.arrowDown);
    await tester.tap(find.byTooltip(l10n.bitrate));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    final bitrate = find.text(l10n.bitrateValueMbps(20));
    final teardown = Completer<void>();
    manager.stopTeardown = teardown.future;
    unawaited(guide.onOpenRecordings!());
    await tester.pump();
    Navigator.of(tester.element(bitrate)).pop<int>(2);
    await tester.pump();
    teardown.complete();
    await tester.pumpAndSettle();

    expect(manager.bitrates, isEmpty);
    expect(topLocation(router), Destinations.liveTvRecordings);
  });

  testWidgets('terminal live recovery displays Retry after retiring its session', (tester) async {
    await pumpPlayer(tester);
    await manager.stop(userInitiated: false);
    manager.publishBringup(PlaybackBringupState(
      phase: PlaybackBringupPhase.failed,
      itemId: 'ard',
      sessionToken: manager.playbackSessionToken,
    ));
    await tester.pump();
    expect(find.text(l10n.retry), findsOneWidget);
    await tester.tap(find.text(l10n.retry));
    await tester.pumpAndSettle();
    expect(manager.playedChannelIds, ['ard', 'ard']);
    expect(find.text(l10n.retry), findsNothing);
  });

  testWidgets('Stop can be retried after teardown fails', (tester) async {
    PlatformDetection.setTvMode(false);
    final returned = <String?>[];
    final router = await pumpRoutedPlayer(
      tester,
      Destinations.liveTvGuide,
      channels: const [ard, zdf],
      onReturn: returned.add,
    );
    await press(tester, LogicalKeyboardKey.channelUp);
    await tester.pumpAndSettle();
    expect(manager.playedChannelIds, ['ard', 'zdf']);
    manager.failNextStop = true;
    await press(tester, LogicalKeyboardKey.arrowDown);
    await tester.tap(find.byTooltip(l10n.guide));
    await tester.pumpAndSettle();
    final openRecordings = tester
        .widget<LiveTvGuideScreen>(find.byType(LiveTvGuideScreen))
        .onOpenRecordings!;
    expect(SystemUi.immersive, isFalse);
    unawaited(openRecordings());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(topLocation(router), Destinations.liveTvPlayer);
    expect(find.text(l10n.liveTvStopFailed), findsOneWidget);
    final restoredDisplayMode = SystemUi.immersive;

    unawaited(openRecordings());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(manager.stops, 2);
    expect(topLocation(router), Destinations.liveTvRecordings);
    expect(returned, ['zdf']);
    expect(restoredDisplayMode, isTrue);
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
        addCurrentProgram: any(named: 'addCurrentProgram'),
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
    await tester.pump(const Duration(seconds: 1));
    expect(find.byTooltip(l10n.playerTooltipSeekBack), findsOneWidget);

    await press(tester, LogicalKeyboardKey.arrowRight);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'LiveTvSkipForward',
    );

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the buttons join the row while paused', (tester) async {
    await pumpPlayer(tester);
    await manager.pause();
    expect(find.byTooltip(l10n.liveTvJumpToLive), findsNothing);

    // A paused stream's window keeps growing without a position update.
    backend.window = const LiveSeekWindow(start: Duration.zero, edge: twoHours);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byTooltip(l10n.playerTooltipSeekBack), findsOneWidget);
    expect(find.byTooltip(l10n.liveTvJumpToLive), findsOneWidget);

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
