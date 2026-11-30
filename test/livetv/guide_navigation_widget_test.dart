import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:custom_tv_text_field/custom_tv_text_field.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:playback_core/playback_core.dart';
import 'package:moonfin/app.dart' show GlobalShortcutScope;
import 'package:moonfin/data/services/access_schedule_service.dart';
import 'package:moonfin/ui/screensaver/screensaver_controller.dart';
import 'package:moonfin/data/viewmodels/live_tv_guide_view_model.dart';
import 'package:moonfin/data/services/user_data_sync.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/ui/navigation/app_router.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:moonfin/ui/screens/livetv/guide/guide_filter_picker.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_filter_rail.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_channel_cell.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_now_next_card.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_program_cell.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_hero_preview.dart';
import 'package:moonfin/ui/screens/livetv/guide/guide_window.dart';
import 'package:moonfin/ui/screens/livetv/guide/guide_layout_profile.dart';
import 'package:moonfin/ui/screens/livetv/live_tv_guide_screen.dart';
import 'package:moonfin/ui/widgets/local_search_field.dart';
import 'package:moonfin/ui/widgets/overlay_sheet.dart' show DialogBackSuppressor;
import 'package:moonfin/util/clock_format.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

// MaterialApp hosts the guide in these tests. Forward Android's system Back
// through the same dismissal check that MoonfinApp uses before its navigator.
class _DialogBackObserver extends WidgetsBindingObserver {
  int suppressed = 0;

  @override
  Future<bool> didPopRoute() async {
    if (!DialogBackSuppressor.consume()) return false;
    suppressed++;
    return true;
  }
}

class _MockMediaServerClient extends Mock implements MediaServerClient {}

class _MockLiveTvApi extends Mock implements LiveTvApi, ChannelGroupApi {}

class _MockImageApi extends Mock implements ImageApi {}

class _MockUserLibrary extends Mock implements UserLibraryApi {}

class _MockPlaybackManager extends Mock implements PlaybackManager {}

class _IdleScreensaver extends Mock implements ScreensaverController {
  @override
  final visible = ValueNotifier(false);
  bool interceptNextBack = false;

  @override
  bool handleKeyEvent(KeyEvent event) {
    if (!interceptNextBack ||
        event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.goBack) {
      return false;
    }
    interceptNextBack = false;
    return true;
  }
  @override
  bool dismissIfVisible() => false;
}

/// Deliberately asymmetric row shapes: differing program durations give the
/// rows differing cell counts and boundaries, which is what makes a drifting
/// vertical move visible as a different cell index.
const _durations = <int>[20, 30, 45, 60, 180];

const _channelCount = 48;

/// One batch is 50 channels, so a lineup past that leaves the tail rows
/// genuinely unloaded, the only honest way to observe a loading row.
const _deferredChannelCount = 60;
const _firstDeferredChannelId = 'ch50';

/// The window's left edge, computed exactly as the screen computes it: the
/// previous quarter hour less the fifteen-minute back-slice. Captured once per
/// test so the fixture and the assertions share one origin.
late DateTime _fixtureWindowStart;

int _durationForRow(int row) => _durations[row % _durations.length];

/// The cell boundaries the screen derives for a row, in minutes from the
/// window start. Mirrors `buildRowCells` over a gapless fixture lineup.
int _cellIndexForRow(int row, int minutesFromWindowStart) =>
    minutesFromWindowStart ~/ _durationForRow(row);

int _minutesIntoRowCell(int row, int cellIndex) =>
    cellIndex * _durationForRow(row);

Map<String, dynamic> _channelRaw(int index) => <String, dynamic>{
  'Id': 'ch$index',
  'Name': 'Channel $index',
  'ChannelNumber': '${index + 1}',
  'ImageTags': <String, dynamic>{},
  'UserData': <String, dynamic>{'IsFavorite': false},
};

List<Map<String, dynamic>> _programsFor(String channelId, {bool sports = false}) {
  final row = int.parse(channelId.substring(2));
  final duration = _durationForRow(row);
  final start = _fixtureWindowStart;
  final programs = <Map<String, dynamic>>[];
  // Twelve hours of listings, so whatever window width the surface derives is
  // tiled edge to edge and every row's cells are whole programs.
  for (var minute = 0; minute < 720; minute += duration) {
    programs.add(<String, dynamic>{
      'Id': '$channelId-p$minute',
      'ChannelId': channelId,
      'Name': '$channelId show $minute',
      'IsSports': sports,
      'StartDate': start.add(Duration(minutes: minute)).toIso8601String(),
      'EndDate': start
          .add(Duration(minutes: minute + duration))
          .toIso8601String(),
    });
  }
  return programs;
}

Widget _hosted(Widget guide, {required bool embedded}) =>
    embedded ? Material(color: Colors.black, child: guide) : guide;

/// `AlertDialog.adaptive` builds a private subclass, which `find.byType` will
/// not match, so match the supertype instead.
final Finder _alertDialog = find.byWidgetPredicate((w) => w is AlertDialog);

/// `pumpAndSettle` can't be used once any row is loading. That row's cell
/// draws an indefinite progress indicator, so frames never stop. Pump a fixed
/// span instead, comfortably past the guide's 200 ms row-scroll animation.
Future<void> _pumpFrames(WidgetTester tester) async {
  for (var i = 0; i < 24; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

/// Send one remote key and let the guide settle its deferred focus frames.
Future<void> _sendKeyAndPump(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await _pumpFrames(tester);
}

/// Drive a real held Select (rather than a tap) through the TV focus path.
Future<void> _holdSelect(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
  await tester.pump(const Duration(milliseconds: 550));
  await _pumpFrames(tester);
  await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
  await _pumpFrames(tester);
}

/// Every focus node in the guide carries a debug label, which is the only
/// handle a test has on the rows' private nodes.
FocusNode _nodeLabelled(WidgetTester tester, String label) => tester
    .widgetList<Focus>(find.byType(Focus))
    .map((focus) => focus.focusNode)
    .whereType<FocusNode>()
    .firstWhere((node) => node.debugLabel == label);

String? _focusedLabel() => FocusManager.instance.primaryFocus?.debugLabel;

String _windowRangeText(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((text) => text.data)
    .whereType<String>()
    .firstWhere((text) => text.contains(' – '));

/// `(row, cellIndex)` of the focused program cell, or null when focus is
/// somewhere else in the guide.
({int row, int index})? _focusedCell() {
  final label = _focusedLabel();
  if (label == null || !label.startsWith('GuideProgramRow')) return null;
  final parts = label.substring('GuideProgramRow'.length).split(':');
  return (row: int.parse(parts[0]), index: int.parse(parts[1]));
}

/// The horizontal scroll offsets of every horizontal scrollable in the guide
/// (the grid and the time header, which are kept in sync).
List<double> _horizontalOffsets(WidgetTester tester) => tester
    .stateList<ScrollableState>(find.byType(Scrollable))
    .where(
      (state) =>
          state.position.axis == Axis.horizontal &&
          state.widget.physics is! NeverScrollableScrollPhysics,
    )
    .map((state) => state.position.pixels)
    .toList();

Future<Map<String, dynamic>> _channelsRequest(LiveTvApi api) => api.getChannels(
  startIndex: any(named: 'startIndex'),
  limit: any(named: 'limit'),
  sortBy: any(named: 'sortBy'),
  sortOrder: any(named: 'sortOrder'),
  fields: any(named: 'fields'),
  enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
  userId: any(named: 'userId'),
);

Future<Map<String, dynamic>> _guideRequest(
  LiveTvApi api, {
  DateTime? start,
  DateTime? end,
}) => api.getGuide(
  startDate: start ?? any(named: 'startDate'),
  endDate: end ?? any(named: 'endDate'),
  channelIds: any(named: 'channelIds'),
  isSports: any(named: 'isSports'),
  fields: any(named: 'fields'),
  enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
  enableImages: any(named: 'enableImages'),
  enableUserData: any(named: 'enableUserData'),
  userId: any(named: 'userId'),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _MockMediaServerClient client;
  late _MockLiveTvApi liveTvApi;

  /// Overridable per test so a lineup can outgrow a single program batch.
  late int channelCount;
  Exception? guideFailure;

  /// When set, any guide request covering this channel is held open until the
  /// test releases it, so its row can be observed mid-load.
  String? deferredChannelId;
  late List<VoidCallback> releaseDeferredGuide;

  setUp(() async {
    await GetIt.instance.reset();
    userDataSync.reset();
    SharedPreferences.setMockInitialValues(const {});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<PreferenceStore>(store);
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));

    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.programmes,
    );
    channelCount = _channelCount;
    guideFailure = null;
    _fixtureWindowStart = guideLeftEdge(DateTime.now());
    deferredChannelId = null;
    releaseDeferredGuide = <VoidCallback>[];

    final playback = _MockPlaybackManager();
    when(() => playback.backend).thenReturn(null);
    when(() => playback.backendChangedStream)
        .thenAnswer((_) => const Stream<PlayerBackend>.empty());
    GetIt.instance.registerSingleton<PlaybackManager>(playback);

    client = _MockMediaServerClient();
    liveTvApi = _MockLiveTvApi();
    when(() => client.liveTvApi).thenReturn(liveTvApi);
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    when(() => client.baseUrl).thenReturn('fixture');
    when(() => liveTvApi.getChannelGroups(userId: 'user'))
        .thenAnswer((_) async => const ChannelGroupLineup({}));
    when(() => client.userId).thenReturn('user');

    when(() => _channelsRequest(liveTvApi)).thenAnswer(
      (_) async => <String, dynamic>{
        'Items': [for (var i = 0; i < channelCount; i++) _channelRaw(i)],
      },
    );

    when(() => _guideRequest(liveTvApi)).thenAnswer((invocation) async {
      if (guideFailure case final failure?) throw failure;
      final ids =
          (invocation.namedArguments[#channelIds] as List?)?.cast<String>() ??
          const <String>[];
      final sportsChannel = invocation.namedArguments[#startDate] == _fixtureWindowStart ? 'ch0' : 'ch1';
      final payload = <String, dynamic>{
        'Items': [for (final id in ids) ..._programsFor(id, sports: id == sportsChannel)],
      };
      final gate = deferredChannelId;
      if (gate == null || !ids.contains(gate)) return payload;

      final completer = Completer<Map<String, dynamic>>();
      releaseDeferredGuide.add(() => completer.complete(payload));
      return completer.future;
    });

    GetIt.instance.registerSingleton<MediaServerClient>(client);
  });

  tearDown(() async {
    await GetIt.instance.reset();
  });

  Future<void> pumpGuide(
    WidgetTester tester, {
    bool miniPlayerMode = false,
    bool? embedded,
    GuideChannel? currentChannel,
    GuideFilterChoice initialFilter = (GuideFilter.all, null),
    Size surface = const Size(900, 700),
    List<NavigatorObserver> observers = const [],
    LiveTvGuideBackController? backController,
    Future<void> Function()? onOpenRecordings,
    void Function(String, GuidePlaybackLineup)? onChannelSelected,
    DateTime Function()? now,
    Locale? locale,
  }) async {
    final openedAt = now?.call() ?? DateTime(2026, 9, 11, 10, 10);
    _fixtureWindowStart = guideLeftEdge(openedAt);
    // Wide enough for a multi-hour window and tall enough for a dozen rows.
    // The guide sizes its own time density to whatever surface it is given.
    tester.view.physicalSize = surface;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: observers,
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        // Embedded mode drops the guide's own Scaffold because the host
        // supplies it. Stand in for that host here.
        home: _hosted(
          LiveTvGuideScreen(
            now: now ?? () => openedAt,
            miniPlayerMode: miniPlayerMode,
            embedded: embedded ?? miniPlayerMode,
            currentChannel: currentChannel,
            initialFilter: initialFilter,
            onChannelSelected: onChannelSelected ?? (miniPlayerMode ? (_, _) {} : null),
            onClose: miniPlayerMode ? () {} : null,
            backController: backController,
            onOpenRecordings: onOpenRecordings,
          ),
          embedded: embedded ?? miniPlayerMode,
        ),
      ),
    );
    // TV labels may keep scrolling, so don't wait for every animation to stop.
    await _pumpFrames(tester);
  }

  Future<void> pumpRoutedGuide(WidgetTester tester, Size size, GoRouter router, {TransitionBuilder? builder}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      routerConfig: router,
      builder: builder,
    ));
    await _pumpFrames(tester);
  }

  void stubGroups(ChannelGroupLineup lineup) =>
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer((_) async => lineup);

  void stubFavoriteChannel(int index) {
    final favorite = _channelRaw(index)
      ..['UserData'] = <String, dynamic>{'IsFavorite': true};
    when(() => _channelsRequest(liveTvApi)).thenAnswer(
      (_) async => <String, dynamic>{
        'Items': [
          for (var i = 0; i < channelCount; i++)
            if (i == index) favorite else _channelRaw(i),
        ],
      },
    );
  }

  void useLayout(InterfaceLayout layout) {
    PlatformDetection.setInterfaceLayout(layout);
    addTearDown(
      () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
    );
  }

  void useTvLayout() => useLayout(InterfaceLayout.tv);

  /// Open the guide through a host route so Back and focus restoration are real.
  Future<void> openGuideRoute(WidgetTester tester, {DateTime Function()? now}) async {
    final openedAt = now?.call() ?? DateTime(2026, 9, 11, 10, 10);
    _fixtureWindowStart = guideLeftEdge(openedAt);
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => LiveTvGuideScreen(now: now ?? () => openedAt),
              ),
            ),
            child: const Text('open guide'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open guide'));
    await tester.pumpAndSettle();
  }

  final picker = find.byType(GuideFilterPicker);
  const phone = Size(390, 844);
  Future<void> tapAndPump(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await _pumpFrames(tester);
  }
  Finder pickerOption(String name) => find.descendant(of: picker, matching: find.text(name));

  LiveTvGuideViewModel guideModel(WidgetTester tester) =>
      (tester.state(find.byType(LiveTvGuideScreen)) as dynamic).debugGuideViewModel as LiveTvGuideViewModel;

  Future<void> focusGuideNode(WidgetTester tester, String label) async {
    _nodeLabelled(tester, label).requestFocus();
    await _pumpFrames(tester);
  }

  Future<void> expectFocusAfter(WidgetTester tester, LogicalKeyboardKey key, String label) async {
    await _sendKeyAndPump(tester, key);
    expect(_focusedLabel(), label);
  }

  testWidgets('replacing filter nodes restores focus to the selected chip', (tester) async {
    useTvLayout();
    const labels = ['All', 'Favorites', 'Sports', 'News'];
    List<FocusNode> makeNodes() => [for (final label in labels) FocusNode(debugLabel: label)];
    final original = makeNodes();
    final replacement = makeNodes();
    final sibling = FocusNode(debugLabel: 'Search');
    addTearDown(() {
      for (final node in [...original, ...replacement, sibling]) {
        node.dispose();
      }
    });
    Future<void> show(List<FocusNode> nodes) async {
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Column(children: [
        Focus(focusNode: sibling, child: const Text('Search')),
        SizedBox(width: 160, child: EpgFilterRail(
          labels: labels, selectedIndex: 2, onSelect: (_) {}, apple: false,
          focusNodeFor: (index) => nodes[index],
        )),
      ]))));
      await _pumpFrames(tester);
    }
    await show(original);
    sibling.requestFocus();
    await _pumpFrames(tester);
    original.first.requestFocus();
    await _pumpFrames(tester);
    expect(original.first.hasFocus, isTrue);
    await show([replacement.first, ...original.skip(1)]);
    expect(original[2].hasPrimaryFocus, isTrue);
    await show(replacement);
    expect(replacement[2].hasFocus, isTrue);
    WidgetsBinding.instance.addPostFrameCallback((_) => sibling.requestFocus());
    await show(original);
    expect(sibling.hasPrimaryFocus, isTrue);
  });

  testWidgets('Favorites stays in view when categories change', (tester) async {
    useTvLayout();
    final nodes = <String, FocusNode>{};
    final gridFocus = FocusNode(debugLabel: 'Programme grid');
    addTearDown(() {
      gridFocus.dispose();
      for (final node in nodes.values) {
        node.dispose();
      }
    });
    Future<void> show(List<String> labels, {int selected = 0}) async {
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Column(children: [
        SizedBox(
          width: 160,
          child: EpgFilterRail(
            labels: labels, selectedIndex: selected, onSelect: (_) {}, apple: false,
            focusNodeFor: (i) => nodes.putIfAbsent(labels[i], () => FocusNode(debugLabel: labels[i])),
          ),
        ),
        Focus(focusNode: gridFocus, child: const Text('Programme grid')),
      ]))));
      await tester.pumpAndSettle();
    }

    await show(['All', 'Favorites']);
    nodes['Favorites']!.requestFocus();
    await tester.pumpAndSettle();
    const expanded = ['All', 'Movies', 'Series', 'Sports', 'News', 'Kids', 'Premiere', 'Favorites'];
    await show(expanded);
    expect(nodes['Favorites']!.hasPrimaryFocus, isTrue);
    final rail = tester.getRect(find.byType(EpgFilterRail));
    final label = tester.getRect(find.text('Favorites'));
    expect(label.left, greaterThanOrEqualTo(rail.left - 1));
    expect(label.right, lessThanOrEqualTo(rail.right + 1));
    await show(expanded, selected: 1);
    expect(nodes['Favorites']!.hasPrimaryFocus, isTrue);
    expect(tester.getRect(find.text('Favorites')).right, lessThanOrEqualTo(rail.right + 1));

    gridFocus.requestFocus();
    await tester.pumpAndSettle();
    await show(['All', 'Kids', 'Favorites'], selected: 2);
    expect(gridFocus.hasPrimaryFocus, isTrue);
    expect(tester.getRect(find.text('Favorites')).right, lessThanOrEqualTo(rail.right + 1));

    await show(['All', 'Premiere', 'Favorites'], selected: 2);
    expect(gridFocus.hasPrimaryFocus, isTrue);
    expect(tester.getRect(find.text('Favorites')).right, lessThanOrEqualTo(rail.right + 1));
  });

  testWidgets('a denied search with no matching stations shows no matches without Retry', (tester) async {
    useLayout(InterfaceLayout.phone);
    const reason = 'Programme listings are restricted for this viewer';
    final request = RequestOptions();
    when(() => _guideRequest(liveTvApi)).thenThrow(DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 403, data: {'message': reason}),
    ));
    await pumpGuide(tester, surface: phone);
    final field = find.byType(TextField);
    final l10n = AppLocalizations.of(tester.element(field));
    await tester.enterText(field, 'station that does not exist');
    await tester.pump(const Duration(milliseconds: 350));
    await _pumpFrames(tester);

    final vm = guideModel(tester);
    expect(vm.listingsAccessDenied, isTrue);
    expect(vm.filteredChannels, isEmpty);
    expect(find.text(l10n.noChannelsFound), findsOneWidget);
    expect(find.textContaining(reason), findsOneWidget);
    expect(find.text(l10n.retry), findsNothing);
  });


  testWidgets('TV guide error Retry is reachable from the window bar', (
    tester,
  ) async {
    useTvLayout();
    guideFailure = Exception('Guide unavailable');
    await openGuideRoute(tester);
    expect(find.text('Retry'), findsOneWidget);
    await focusGuideNode(tester, 'GuideWindowBar:0');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideErrorRetry');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowUp, 'GuideWindowBar:0');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideErrorRetry');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('open guide'), findsOneWidget);
  });

  testWidgets('leaving the desktop Guide keeps a held Enter off the previous screen', (tester) async {
    useLayout(InterfaceLayout.desktop);
    final screensaver = _IdleScreensaver();
    GetIt.instance.registerSingleton<ScreensaverController>(screensaver);
    addTearDown(screensaver.visible.dispose);
    GetIt.instance.registerSingleton<AccessScheduleService>(
      AccessScheduleService(loadSchedules: (_) async => [], onBlocked: () async {}),
      dispose: (service) => service.dispose(),
    );
    final previousButton = FocusNode();
    addTearDown(previousButton.dispose);
    var activations = 0;
    var enterReleases = 0;
    var enterRepeats = 0;
    final router = GoRouter(initialLocation: '/guide', routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => Focus(
          canRequestFocus: false,
          onKeyEvent: (_, event) {
            if (event.logicalKey == LogicalKeyboardKey.enter) {
              if (event is KeyUpEvent) enterReleases++;
              if (event is KeyRepeatEvent) enterRepeats++;
            }
            return KeyEventResult.ignored;
          },
          child: TextButton(
            focusNode: previousButton,
            onPressed: () => activations++,
            child: const Text('Previous action'),
          ),
        ),
        routes: [GoRoute(path: 'guide', builder: (_, _) => const LiveTvGuideScreen())],
      ),
    ]);
    await pumpRoutedGuide(tester, const Size(900, 700), router,
        builder: (_, child) => GlobalShortcutScope(child: child!));
    await focusGuideNode(tester, 'GuideChannel:0');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    Navigator.of(tester.element(find.byType(LiveTvGuideScreen))).pop();
    await tester.pumpAndSettle();
    expect(find.byType(LiveTvGuideScreen), findsNothing);
    previousButton.requestFocus();
    await tester.pump();
    expect(previousButton.hasPrimaryFocus, isTrue);

    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(activations, 0);
    expect(enterReleases, 0);
    expect(enterRepeats, 0);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.enter);
    expect(activations, 1);
    expect(enterReleases, 1);
  });

  testWidgets('Retry after midnight shows the current date and schedule', (tester) async {
    useTvLayout();
    var now = DateTime(2026, 9, 11, 23, 55);
    when(() => _channelsRequest(liveTvApi)).thenThrow(StateError('offline'));
    await openGuideRoute(tester, now: () => now);
    final vm = guideModel(tester);
    expect(vm.state, GuideState.error);

    now = now.add(const Duration(minutes: 10));
    final liveStart = guideLeftEdge(now);
    when(() => _channelsRequest(liveTvApi)).thenAnswer(
      (_) async => {'Items': [for (var i = 0; i < 8; i++) _channelRaw(i)]},
    );
    when(() => _guideRequest(liveTvApi, start: liveStart)).thenAnswer((_) async => {
      'Items': [
        {
          ..._programsFor('ch0').first,
          'Name': 'After midnight',
          'StartDate': liveStart.toIso8601String(),
          'EndDate': liveStart.add(const Duration(hours: 1)).toIso8601String(),
        },
      ],
    });
    await focusGuideNode(tester, 'GuideErrorRetry');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);

    verify(() => _guideRequest(liveTvApi, start: liveStart)).called(1);
    expect(vm.state, GuideState.ready);
    expect(vm.windowStart, liveStart);
    expect(vm.atLivePosition, isTrue);
    expect(DateUtils.isSameDay(vm.guideDate, now), isTrue);
    expect(_windowRangeText(tester), contains('Sat'));
    expect(find.text('After midnight'), findsWidgets);
  });

  testWidgets('using Search during opening keeps focus on subsequent paging controls', (tester) async {
    useTvLayout();
    channelCount = 8;
    deferredChannelId = 'ch0';
    await pumpGuide(tester);
    final vm = guideModel(tester);
    expect(vm.state, GuideState.loading);
    await focusGuideNode(tester, 'GuideSearch');
    tester.widget<LocalSearchField>(find.byType(LocalSearchField)).controller.text = 'Channel 4';
    await _pumpFrames(tester);
    deferredChannelId = null;
    expect(releaseDeferredGuide, hasLength(1));
    releaseDeferredGuide.removeAt(0)();
    await _pumpFrames(tester);
    expect(vm.state, GuideState.ready);
    expect(vm.filteredChannels.map((channel) => channel.id), ['ch4']);
    expect(_focusedLabel(), 'GuideSearch');

    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowDown);
    expect(_focusedLabel(), startsWith('GuideWindowBar:'));
    await focusGuideNode(tester, 'GuideWindowBar:2');
    final start = vm.windowStart;
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    expect(vm.windowStart, isNot(start));
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(_focusedLabel(), 'GuideWindowBar:2');
  });

  testWidgets('opening the Guide restores the saved station after the first lineup is reordered', (tester) async {
    useTvLayout();
    channelCount = 16;
    deferredChannelId = 'ch0';
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvLastChannelId, 'ch5');
    await pumpGuide(tester);
    final vm = guideModel(tester);
    expect(vm.state, GuideState.loading);

    int? originalRow;
    void reorderWhenReady() {
      if (vm.state != GuideState.ready) return;
      vm.removeListener(reorderWhenReady);
      originalRow = vm.filteredChannels.indexWhere((channel) => channel.id == 'ch5');
      scheduleMicrotask(() => vm.setSortBy(ChannelSortBy.name));
    }
    vm.addListener(reorderWhenReady);

    deferredChannelId = null;
    expect(releaseDeferredGuide, hasLength(1));
    releaseDeferredGuide.removeAt(0)();
    await _pumpFrames(tester);
    final row = vm.filteredChannels.indexWhere((channel) => channel.id == 'ch5');
    expect(originalRow, greaterThanOrEqualTo(0));
    expect(row, isNot(originalRow));
    expect(_focusedLabel(), 'GuideChannel:$row');
  });

  // A wider guide needs more time slots than the 900-point fixture.
  Duration resizedGuideWindow(Size size) {
    final area = guideAvailableArea(
      maxWidth: size.width,
      maxHeight: size.height,
      landscape: true,
      miniPlayerMode: false,
    );
    return GuideLayoutProfile.fromAvailableArea(
      availableWidth: area.width,
      availableHeight: area.height,
    ).guideWindow;
  }

  for (final hour in [12, 23]) {
    testWidgets('Right retries a failed page from $hour:45 without moving remote focus', (tester) async {
      useTvLayout();
      await pumpGuide(tester);
      final today = DateTime.now();
      _fixtureWindowStart = DateTime(today.year, today.month, today.day + 1, hour, 45);
      await guideModel(tester).setWindowStart(_fixtureWindowStart);
      await _pumpFrames(tester);

      // Row 4 has one program spanning the visible window.
      final cell = _nodeLabelled(tester, 'GuideProgramRow4:0');
      cell.requestFocus();
      await _pumpFrames(tester);
      final range = _windowRangeText(tester);
      final target = _fixtureWindowStart.add(const Duration(minutes: 30));
      final context = tester.element(find.byType(LiveTvGuideScreen));
      final label = DateUtils.isSameDay(target, _fixtureWindowStart)
          ? formatClockTime(target, use24Hour: GetIt.instance<UserPreferences>().get(UserPreferences.use24HourClock))
          : MaterialLocalizations.of(context).formatMediumDate(target);
      final notice = find.text(AppLocalizations.of(context).guideWindowLoadFailed(label));
      final expectedEnd = target.add(guideModel(tester).guideWindow);
      clearInteractions(liveTvApi);

      guideFailure = Exception('offline');
      await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
      verify(() => _guideRequest(liveTvApi, start: target, end: expectedEnd)).called(1);
      expect(_windowRangeText(tester), range);
      expect(FocusManager.instance.primaryFocus, same(cell));
      expect(notice, findsOneWidget);

      guideFailure = null;
      await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
      verify(() => _guideRequest(liveTvApi, start: target, end: expectedEnd)).called(1);
      expect(_windowRangeText(tester), isNot(range));
      expect(guideModel(tester).windowStart, target);
      expect(notice, findsNothing);
    });
  }

  testWidgets('paging back at the history limit cancels an unfinished forward page', (tester) async {
    useTvLayout();
    final now = DateTime(2026, 9, 11, 10, 10);
    await pumpGuide(tester, now: () => now);
    final vm = guideModel(tester);
    final floor = guideLeftEdge(now).subtract(const Duration(hours: 24));
    await vm.setWindowStart(floor);
    await _pumpFrames(tester);
    deferredChannelId = 'ch0';
    await tapAndPump(tester, find.byIcon(Icons.chevron_right).first);
    expect(vm.pendingWindowStart, floor.add(vm.guideWindow));
    await tapAndPump(tester, find.byIcon(Icons.chevron_left).first);
    expect(vm.pendingWindowStart, isNull);
    releaseDeferredGuide.single();
    await _pumpFrames(tester);
    expect(vm.windowStart, floor);
  });

  testWidgets('a superseded page cannot overwrite the newer failure notice', (tester) async {
    useTvLayout();
    channelCount = 8;
    await pumpGuide(tester);
    final vm = guideModel(tester);
    final today = DateTime.now();
    _fixtureWindowStart = DateTime(today.year, today.month, today.day + 1, 10);
    await vm.setWindowStart(_fixtureWindowStart);
    await _pumpFrames(tester);

    deferredChannelId = 'ch0';
    await tapAndPump(tester, find.byIcon(Icons.chevron_right).first);
    expect(vm.pendingWindowStart, _fixtureWindowStart.add(vm.guideWindow));
    expect(releaseDeferredGuide, hasLength(1));

    // Right at the row edge requests 10:30 while the full-page move is pending.
    guideFailure = TimeoutException('offline');
    await focusGuideNode(tester, 'GuideProgramRow4:0');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
    final notice = find.textContaining('Couldn’t load');
    final message = tester.widget<Text>(notice).data!;
    expect(message, contains('10:30'));
    releaseDeferredGuide.single();
    await _pumpFrames(tester);
    expect(tester.widget<Text>(notice).data, message);
    expect(vm.windowStart, _fixtureWindowStart);
  });

  for (final lateFailure in [false, true]) {
    testWidgets('a denied Now reload ignores the canceled Next page (failure: $lateFailure)', (tester) async {
      useTvLayout();
      channelCount = 8;
      await pumpGuide(tester);
      final vm = guideModel(tester);
      final start = vm.windowStart;
      final next = vm.windowEnd;
      final pendingPage = Completer<Map<String, dynamic>>();
      when(() => _guideRequest(liveTvApi, start: next)).thenAnswer((_) => pendingPage.future);
      await tapAndPump(tester, find.byIcon(Icons.chevron_right).first);
      expect(vm.pendingWindowStart, next);
      verify(() => _guideRequest(liveTvApi, start: next)).called(1);

      final request = RequestOptions();
      when(() => _guideRequest(liveTvApi, start: start)).thenThrow(DioException(
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 403),
      ));
      await tapAndPump(tester, find.text('Now'));
      expect(vm.listingsAccessDenied, isTrue);
      expect(find.textContaining('Couldn’t load'), findsNothing);
      if (lateFailure) {
        pendingPage.completeError(TimeoutException('Next listings unavailable'));
      } else {
        pendingPage.complete({'Items': _programsFor('ch0')});
      }
      await _pumpFrames(tester);

      expect(vm.windowStart, start);
      expect(vm.listingsAccessDenied, isTrue);
      expect(find.textContaining('Couldn’t load'), findsNothing);
    });
  }

  for (final timing in ['before', 'after']) {
    testWidgets('paging uses the original width when restored $timing a resize failure', (tester) async {
      await pumpGuide(tester);
      final vm = guideModel(tester);
      final size = tester.view.physicalSize;
      final window = vm.guideWindow;
      final start = vm.windowStart;
      final resize = Completer<Map<String, dynamic>>();
      final resizeWidths = <Duration>[];
      when(() => _guideRequest(liveTvApi)).thenAnswer((call) {
        final from = call.namedArguments[#startDate] as DateTime;
        final to = call.namedArguments[#endDate] as DateTime;
        resizeWidths.add(to.difference(from));
        return resize.future;
      });
      tester.view.physicalSize = const Size(1700, 700);
      await _pumpFrames(tester);
      expect(resizeWidths, contains(greaterThan(window)));
      if (timing == 'before') {
        tester.view.physicalSize = size;
        await _pumpFrames(tester);
      }
      resize.completeError(Exception('resize failed'));
      await _pumpFrames(tester);
      tester.view.physicalSize = size;
      await _pumpFrames(tester);
      expect(vm.guideWindow, window);

      final pageRequests = <(DateTime, DateTime)>{};
      when(() => _guideRequest(liveTvApi)).thenAnswer((call) async {
        pageRequests.add((
          call.namedArguments[#startDate] as DateTime,
          call.namedArguments[#endDate] as DateTime,
        ));
        return {'Items': []};
      });
      await tester.tap(find.byIcon(Icons.chevron_right).first);
      await _pumpFrames(tester);
      final nextStart = start.add(window);
      expect(pageRequests, {(nextStart, nextStart.add(window))});
      expect(vm.windowStart, nextStart);
      expect(vm.guideWindow, window);
    });
  }

  testWidgets('Browse takes the focused filter’s place when a reload adds channel groups', (tester) async {
    useTvLayout();
    var now = DateTime(2026, 11, 28, 10);
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.both);
    stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
    await pumpGuide(tester, now: () => now);
    await focusGuideNode(tester, 'GuideFilter:${GuideFilter.sports.index}');
    now = now.add(const Duration(hours: 2));
    stubGroups(const ChannelGroupLineup({'ch0': {'Local'}}, programmeCategories: {'sports'}));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _pumpFrames(tester);
    expect(find.byType(EpgFilterRail), findsNothing);
    expect(_focusedLabel(), 'GuideBrowse');
  });

  testWidgets('Left returns to the station when a future window loses listings access', (tester) async {
    useTvLayout();
    await pumpGuide(tester);
    final vm = guideModel(tester);
    final futureStart = vm.windowEnd;
    expect(await vm.setWindowStart(futureStart), isTrue);
    expect(vm.windowStart, futureStart);
    final request = RequestOptions();
    when(() => _guideRequest(liveTvApi)).thenThrow(DioException(
      requestOptions: request, response: Response(requestOptions: request, statusCode: 403),
    ));
    await vm.recordingChanged();
    await _pumpFrames(tester);
    expect(vm.listingsAccessDenied, isTrue);
    await focusGuideNode(tester, 'GuideChannel:0');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
    expect(_focusedCell()?.row, 0);
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowLeft, 'GuideChannel:0');
    expect(vm.windowStart, futureStart);
  });

  testWidgets('a date change keeps focus in channel search when its listings arrive', (tester) async {
    useTvLayout();
    channelCount = 1;
    final now = DateTime(2026, 9, 11, 13);
    await pumpGuide(tester, now: () => now);
    final vm = guideModel(tester);
    await focusGuideNode(tester, 'GuideProgramRow0:0');
    await tapAndPump(tester, find.byIcon(Icons.calendar_today));
    final calendar = find.byType(CalendarDatePicker);
    await tapAndPump(tester, find.descendant(of: calendar, matching: find.text('12')));
    deferredChannelId = 'ch0';
    _fixtureWindowStart = DateTime(2026, 9, 12, vm.windowStart.hour);
    await tapAndPump(tester, find.text('OK'));
    expect(releaseDeferredGuide, hasLength(1));
    verify(() => _guideRequest(liveTvApi, start: _fixtureWindowStart)).called(1);
    await focusGuideNode(tester, 'GuideSearch');
    expect(_focusedLabel(), 'GuideSearch');
    releaseDeferredGuide.single();
    await _pumpFrames(tester);
    expect(vm.windowStart, _fixtureWindowStart);
    expect(_focusedLabel(), 'GuideSearch');
  });

  testWidgets('choosing a date shows a notice when listings access is denied', (tester) async {
    final request = RequestOptions();
    when(() => _guideRequest(liveTvApi)).thenThrow(DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 403),
    ));
    await pumpGuide(tester, surface: phone);
    final vm = guideModel(tester);
    expect(vm.listingsAccessDenied, isTrue);
    expect(vm.filteredChannels, isNotEmpty);
    final start = vm.guideDate;
    final target = DateUtils.addDaysToDate(start, start.day == 1 ? 1 : -1);
    await tapAndPump(tester, find.byIcon(Icons.calendar_today));
    final calendar = find.byType(CalendarDatePicker);
    await tapAndPump(tester, find.descendant(of: calendar, matching: find.text('${target.day}')));
    await tapAndPump(tester, find.text('OK'));
    expect(vm.guideDate, start);
    final context = tester.element(find.byType(LiveTvGuideScreen));
    final date = MaterialLocalizations.of(context).formatMediumDate(target);
    expect(find.text(AppLocalizations.of(context).guideWindowLoadFailed(date)), findsOneWidget);
  });

  GoRouter guideWithPlayerRoute({GuideFilterChoice initialFilter = (GuideFilter.all, null)}) => GoRouter(routes: [
    GoRoute(path: '/', builder: (_, _) => LiveTvGuideScreen(initialFilter: initialFilter)),
    GoRoute(path: Destinations.liveTvPlayer, builder: (_, state) {
      final extra = state.extra as Map;
      final channels = extra['channels'] as List<GuideChannel>;
      return Text('Playing ${channels[extra['startIndex'] as int].id}');
    }),
  ]);

  testWidgets('Now/Next shows the listings denial reason alongside tunable channels', (tester) async {
    useLayout(InterfaceLayout.phone);
    await GetIt.instance<UserPreferences>().set(UserPreferences.epgMobileView, EpgMobileView.list);
    final request = RequestOptions();
    const reason = 'Programme listings are restricted for this viewer';
    when(() => _guideRequest(liveTvApi)).thenThrow(DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 403, data: {'message': reason}),
    ));
    await pumpRoutedGuide(tester, phone, guideWithPlayerRoute());
    expect(find.textContaining(reason), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    await tapAndPump(tester, find.text('Channel 0'));
    expect(find.text('Playing ch0'), findsOneWidget);
  });

  testWidgets('the TV grid explains missing listings and keeps the station selectable', (tester) async {
    useTvLayout();
    const reason = 'Programme listings are restricted for this viewer';
    final request = RequestOptions();
    when(() => _guideRequest(liveTvApi)).thenThrow(DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 403, data: {'message': reason}),
    ));
    await pumpRoutedGuide(tester, const Size(900, 700), guideWithPlayerRoute());
    expect(find.textContaining(reason), findsOneWidget);
    expect(
      find.byWidgetPredicate((widget) => widget is EpgProgramCell &&
          widget.failed && widget.failureIcon == Icons.info_outline),
      findsWidgets,
    );
    expect(find.descendant(of: find.byType(EpgProgramCell), matching: find.byIcon(Icons.refresh)), findsNothing);
    await focusGuideNode(tester, 'GuideChannel:0');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    expect(find.text('Playing ch0'), findsOneWidget);
  });

  testWidgets('a failed same-day picker request names the selected date', (tester) async {
    final now = DateTime(2026, 9, 11, 10, 30);
    await pumpGuide(tester, surface: phone, now: () => now);
    final vm = guideModel(tester);
    final today = vm.guideDate;
    final start = DateTime(today.year, today.month, today.day, 10, 30);
    await vm.setWindowStart(start);
    await _pumpFrames(tester);
    guideFailure = TimeoutException('Listings unavailable');
    await tapAndPump(tester, find.byIcon(Icons.calendar_today));
    expect(tester.widget<CalendarDatePicker>(find.byType(CalendarDatePicker)).currentDate,
        DateUtils.dateOnly(now));
    await tapAndPump(tester, find.text('OK'));

    final context = tester.element(find.byType(LiveTvGuideScreen));
    final date = MaterialLocalizations.of(context).formatMediumDate(start);
    expect(find.text(AppLocalizations.of(context).guideWindowLoadFailed(date)), findsOneWidget);
    expect(vm.windowStart, start);
  });

  testWidgets('the grid marks the program airing at the Guide time as live', (tester) async {
    final now = DateTime(2026, 9, 11, 10, 10);
    await pumpGuide(tester, now: () => now);
    final cell = tester.widgetList<EpgProgramCell>(find.byType(EpgProgramCell))
        .firstWhere((cell) => cell.title == 'ch0 show 0');
    expect(cell.isLive, isTrue);
    expect(cell.isPast, isFalse);
  });

  testWidgets('a recording recovery lets the Guide resize before an obsolete page replies', (tester) async {
    await pumpGuide(tester);
    final vm = guideModel(tester);
    final oldStart = vm.windowStart;
    final target = vm.windowEnd;
    final held = Completer<Map<String, dynamic>>();
    var failRecording = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      if (inv.namedArguments[#startDate] == target) return held.future;
      if (failRecording) {
        failRecording = false;
        throw const FormatException('Invalid recording refresh');
      }
      return {'Items': []};
    });
    final move = vm.setWindowStart(target);
    const wider = Size(1700, 700);
    tester.view.physicalSize = wider;
    await _pumpFrames(tester);
    expect(vm.guideWindow, isNot(resizedGuideWindow(wider)));
    failRecording = true;
    await vm.recordingChanged();
    await _pumpFrames(tester);
    expect(vm.guideWindow, resizedGuideWindow(wider));
    held.complete({'Items': []});
    expect(await move, isFalse);
    await _pumpFrames(tester);
    expect(vm.windowStart, oldStart);
    expect(vm.guideWindow, resizedGuideWindow(wider));
  });

  for (final reloadDuringRequest in [false, true]) {
    testWidgets('a guide reload during resize finishes at the visible width (request pending=$reloadDuringRequest)', (tester) async {
      await pumpGuide(tester);
      final vm = guideModel(tester);
      final original = vm.guideWindow;
      const wider = Size(1700, 700);
      final expected = resizedGuideWindow(wider);
      expect(expected, isNot(original));
      if (reloadDuringRequest) {
        final held = Completer<Map<String, dynamic>>();
        var waiting = false;
        when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
          final from = inv.namedArguments[#startDate] as DateTime;
          final to = inv.namedArguments[#endDate] as DateTime;
          if (!waiting && to.difference(from) == expected) {
            waiting = true;
            return held.future;
          }
          final ids = (inv.namedArguments[#channelIds] as List).cast<String>();
          return {'Items': [for (final id in ids) ..._programsFor(id)]};
        });
        tester.view.physicalSize = wider;
        await _pumpFrames(tester);
        expect(waiting, isTrue);
        await vm.load(window: original, windowStart: vm.windowStart);
        expect(vm.guideWindow, original);
        held.complete({'Items': []});
      } else {
        final channels = Completer<Map<String, dynamic>>();
        when(() => _channelsRequest(liveTvApi)).thenAnswer((_) => channels.future);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          unawaited(vm.load(window: original, windowStart: vm.windowStart));
        });
        tester.view.physicalSize = wider;
        await tester.pump();
        expect(vm.state, GuideState.loading);
        channels.complete({'Items': [for (var i = 0; i < channelCount; i++) _channelRaw(i)]});
      }
      await _pumpFrames(tester);
      expect(vm.state, GuideState.ready);
      expect(vm.guideWindow, expected);
    });
  }

  for (final (layout, moveFocus) in [
    (InterfaceLayout.tv, false),
    (InterfaceLayout.tv, true),
    (InterfaceLayout.phone, false),
  ]) {
    testWidgets('empty and partly loaded categories can retry on ${layout.name} (move focus: $moveFocus)', (
      tester,
    ) async {
      PlatformDetection.setInterfaceLayout(layout);
      addTearDown(
        () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
      );
      channelCount = 2;
      final failed = {'ch0', 'ch1'};
      Completer<void>? retry;
      stubGroups(const ChannelGroupLineup(
          {},
          programmeCategories: {'sports'},
        ));
      when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
        final ids =
            (inv.namedArguments[#channelIds] as List?)?.cast<String>() ??
            const <String>[];
        if (inv.namedArguments[#isSports] != true) {
          return {'Items': [for (final id in ids) ..._programsFor(id)]};
        }
        if (retry != null) await retry.future;
        return {
          'Items': [for (final id in ids.where((id) => !failed.contains(id)))
            ..._programsFor(id, sports: true)],
          'FailedChannelIds': ids.where(failed.contains).toList(),
        };
      });

      await pumpGuide(
        tester,
        surface: layout == InterfaceLayout.phone
            ? const Size(390, 844)
            : const Size(900, 700),
      );
      final vm = guideModel(tester);
      vm.setFilter(GuideFilter.sports);
      await _pumpFrames(tester);
      expect(vm.hasFailedCategoryListings, isTrue);
      expect(find.text('Failed to load'), findsOneWidget);
      expect(find.text('No channels found'), findsNothing);
      if (layout == InterfaceLayout.tv) {
        await focusGuideNode(tester, 'GuideWindowBar:0');
        await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideCategoryRetry');
        await expectFocusAfter(tester, LogicalKeyboardKey.arrowUp, 'GuideWindowBar:0');
      }

      failed.remove('ch1');
      await tester.tap(find.text('Retry'));
      await _pumpFrames(tester);
      expect(vm.filteredChannels.map((c) => c.id), ['ch1']);
      final partialRetry = find.text('Some listings failed to load. Retry');
      expect(partialRetry, findsOneWidget);
      if (layout == InterfaceLayout.tv) {
        await focusGuideNode(tester, 'GuideWindowBar:0');
        await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideCategoryRetry');
        await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideChannel:0');
        await expectFocusAfter(tester, LogicalKeyboardKey.arrowUp, 'GuideCategoryRetry');
      }
      failed.clear();
      if (layout == InterfaceLayout.tv) {
        retry = Completer<void>();
        await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
        expect(vm.retryingCategoryListings, isTrue);
        expect(_focusedLabel(), 'GuideCategoryRetry');
        if (moveFocus) {
          await expectFocusAfter(tester, LogicalKeyboardKey.arrowUp, 'GuideWindowBar:0');
        }
        retry.complete();
      } else {
        await tester.tap(partialRetry);
      }
      await _pumpFrames(tester);
      expect(vm.hasFailedCategoryListings, isFalse);
      expect(vm.filteredChannels.map((c) => c.id), ['ch0', 'ch1']);
      if (layout == InterfaceLayout.tv) {
        expect(_focusedLabel(), moveFocus ? 'GuideWindowBar:0' : 'GuideChannel:0');
      }
      expect(partialRetry, findsNothing);
      expect(find.text('Failed to load'), findsNothing);
    });
  }

  testWidgets('paging the program grid keeps its target station when a Sports retry inserts a row', (tester) async {
    useTvLayout();
    channelCount = 48;
    stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
    Completer<void>? retry;
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      final ids = (inv.namedArguments[#channelIds] as List).cast<String>();
      final sports = inv.namedArguments[#isSports] == true;
      if (sports && retry != null) await retry.future;
      final missing = sports && retry == null && ids.contains('ch0');
      return {
        'Items': [for (final id in ids)
          if (!missing || id != 'ch0') ..._programsFor(id, sports: true)],
        if (missing) 'FailedChannelIds': ['ch0'],
      };
    });
    await pumpGuide(tester, surface: const Size(1920, 1080));
    final vm = guideModel(tester)..setFilter(GuideFilter.sports);
    await _pumpFrames(tester);
    expect(vm.filteredChannels.first.id, 'ch1');
    retry = Completer<void>();
    await tester.tap(find.text('Some listings failed to load. Retry'));
    await _pumpFrames(tester);
    expect(vm.retryingCategoryListings, isTrue);
    await focusGuideNode(tester, 'GuideProgramRow0:0');
    await tester.sendKeyEvent(LogicalKeyboardKey.mediaFastForward);
    await tester.pump();
    // The first page is mounted. The second is still scrolling into view.
    final pageRows = _focusedCell()!.row;
    expect(pageRows, greaterThan(0));
    final targetId = vm.filteredChannels[2 * pageRows].id;
    await tester.sendKeyEvent(LogicalKeyboardKey.mediaFastForward);
    await tester.pump();
    expect(_focusedCell()!.row, pageRows, reason: 'the second page is still offscreen');
    retry.complete();
    await _pumpFrames(tester);
    expect(vm.filteredChannels.first.id, 'ch0');
    final focused = _focusedCell();
    expect(focused == null ? _focusedLabel() : vm.filteredChannels[focused.row].id, targetId);
  });

  testWidgets('Down from the window bar restores a channel scrolled out of view', (tester) async {
    useLayout(InterfaceLayout.desktop);
    channelCount = 48;
    await pumpGuide(tester, surface: const Size(1280, 720));
    await focusGuideNode(tester, 'GuideChannel:0');
    final first = _nodeLabelled(tester, 'GuideChannel:0');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowUp, 'GuideWindowBar:0');

    final program = tester.element(find.byType(EpgProgramCell).first);
    final scroll = Scrollable.of(program, axis: Axis.vertical).position;
    scroll.jumpTo(scroll.maxScrollExtent / 2);
    await _pumpFrames(tester);
    expect(first.context?.mounted, isNot(true));
    expect(_focusedLabel(), 'GuideWindowBar:0');

    await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideChannel:0');
    expect(scroll.pixels, 0);
  });

  testWidgets('switching to Favorites scrolls to the first replacement row', (tester) async {
    useTvLayout();
    channelCount = 40;
    when(() => _channelsRequest(liveTvApi)).thenAnswer((_) async => {
      'Items': [
        for (var i = 0; i < channelCount; i++)
          {..._channelRaw(i), 'UserData': {'IsFavorite': i != 18}},
      ],
    });
    await pumpGuide(tester, surface: const Size(1280, 720));
    final vm = guideModel(tester);
    expect(vm.filter, GuideFilter.all);
    final grid = Scrollable.of(tester.element(find.byType(EpgProgramCell).first), axis: Axis.vertical);
    final rowHeight = tester.getSize(find.byType(EpgChannelCell).first).height;
    grid.position.jumpTo(18 * rowHeight);
    await _pumpFrames(tester);
    await focusGuideNode(tester, 'GuideProgramRow18:0');
    expect(grid.position.pixels, greaterThan(0));
    await focusGuideNode(tester, 'GuideFilter:${GuideFilter.favorites.index}');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    expect(vm.filter, GuideFilter.favorites);
    expect(vm.filteredChannels.any((channel) => channel.id == 'ch18'), isFalse);
    expect(grid.position.pixels, 0);
  });

  testWidgets('category Retry returns focus to the visible rows after scrolling', (tester) async {
    useTvLayout();
    channelCount = 48;
    var recovered = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      final ids = (inv.namedArguments[#channelIds] as List).cast<String>();
      final category = inv.namedArguments[#isSports] == true;
      return {
        'Items': [
          for (final id in ids)
            if (!category || id != 'ch47') ..._programsFor(id, sports: true),
        ],
        if (category && !recovered && ids.contains('ch47')) 'FailedChannelIds': ['ch47'],
      };
    });
    await pumpGuide(tester, surface: const Size(1280, 720));
    final vm = guideModel(tester)..setFilter(GuideFilter.sports);
    await _pumpFrames(tester);
    final channelIds = vm.filteredChannels.map((channel) => channel.id).toList();
    expect(vm.hasFailedCategoryListings, isTrue);
    await focusGuideNode(tester, 'GuideCategoryRetry');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideChannel:0');
    final firstNode = _nodeLabelled(tester, 'GuideChannel:0');

    final grid = Scrollable.of(tester.element(find.byType(EpgProgramCell).first), axis: Axis.vertical);
    final rowHeight = tester.getSize(find.byType(EpgChannelCell).first).height;
    final offset = 15 * rowHeight;
    grid.position.jumpTo(offset);
    await _pumpFrames(tester);
    await focusGuideNode(tester, 'GuideCategoryRetry');
    expect(firstNode.context?.mounted, isNot(true));
    expect(grid.position.pixels, offset);

    recovered = true;
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    expect(vm.hasFailedCategoryListings, isFalse);
    expect(vm.filteredChannels.map((channel) => channel.id), channelIds);
    expect(_focusedLabel(), startsWith('GuideChannel:'));
    final focusedCell = find.descendant(
      of: find.byWidgetPredicate(
        (widget) => widget is Focus &&
            widget.focusNode == FocusManager.instance.primaryFocus,
      ),
      matching: find.byType(EpgChannelCell),
    );
    expect(focusedCell.hitTestable(), findsOneWidget);
    expect(grid.position.pixels, offset);
  });

  testWidgets('a Sports retry cannot transfer a touch hold to the inserted station', (tester) async {
    useLayout(InterfaceLayout.phone);
    await GetIt.instance<UserPreferences>().set(UserPreferences.epgMobileView, EpgMobileView.grid);
    channelCount = 2;
    stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
    final api = _MockUserLibrary();
    when(() => client.userLibraryApi).thenReturn(api);
    when(() => api.markFavorite(any())).thenAnswer((_) async {});
    final release = Completer<void>();
    var retrying = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((call) async {
      final ids = (call.namedArguments[#channelIds] as List).cast<String>();
      final sports = call.namedArguments[#isSports] == true;
      if (sports && retrying) await release.future;
      return {
        'Items': [
          for (final id in ids)
            if (!sports || retrying || id == 'ch1') ..._programsFor(id, sports: true),
        ],
        if (sports && !retrying && ids.contains('ch0')) 'FailedChannelIds': ['ch0'],
      };
    });
    await pumpGuide(tester, initialFilter: (GuideFilter.sports, null), surface: phone);
    final vm = guideModel(tester);
    expect(vm.filteredChannels.single.id, 'ch1');
    expect(vm.hasFailedCategoryListings, isTrue);

    retrying = true;
    final l10n = AppLocalizations.of(tester.element(find.byType(LiveTvGuideScreen)));
    await tester.tap(find.text(l10n.retryMissingGuideListings).hitTestable());
    await tester.pump();
    expect(vm.retryingCategoryListings, isTrue);
    Finder station(String name) => find.byWidgetPredicate(
      (widget) => widget is EpgChannelCell && widget.name == name,
    );
    final original = tester.getCenter(station('Channel 1').hitTestable());
    final finger = await tester.startGesture(original);
    release.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(vm.filteredChannels.first.id, 'ch0');
    expect(station('Channel 0').hitTestable(), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 550));
    await finger.up();
    await tester.pump();
    verifyNever(() => api.markFavorite(any()));

    await tester.longPress(station('Channel 0'));
    await tester.pump();
    verify(() => api.markFavorite('ch0')).called(1);
  });

  for (final compact in [false, true]) {
    testWidgets('a phone list touch hold does not move to a replacement station (compact: $compact)', (tester) async {
      useLayout(InterfaceLayout.phone);
      userDataSync.reset();
      addTearDown(userDataSync.reset);
      await GetIt.instance<UserPreferences>().set(UserPreferences.epgMobileView, EpgMobileView.list);
      final api = _MockUserLibrary();
      when(() => client.userLibraryApi).thenReturn(api);
      when(() => api.unmarkFavorite(any())).thenAnswer((_) async {});
      when(() => api.markFavorite(any())).thenAnswer((_) async {});
      when(() => _channelsRequest(liveTvApi)).thenAnswer((_) async => {
        'Items': [
          for (var index = 0; index < 2; index++)
            {..._channelRaw(index), 'UserData': {'IsFavorite': true}},
        ],
      });
      await pumpGuide(tester, initialFilter: (GuideFilter.favorites, null), surface: phone);
      if (compact) {
        await tester.tap(find.byType(TextField));
        tester.view.viewInsets = const FakeViewPadding(bottom: 700);
        await _pumpFrames(tester);
      }
      Finder station(String name) => compact
          ? find.widgetWithText(ListTile, name).hitTestable()
          : find.descendant(of: find.byType(EpgNowNextCard), matching: find.text(name)).hitTestable();

      final vm = guideModel(tester);
      expect(vm.filteredChannels.map((row) => row.id), ['ch0', 'ch1']);
      final finger = await tester.startGesture(tester.getCenter(station('Channel 0')));
      final key = channelFavoriteKey(vm.channelForId('ch0')!.rawData)!;
      userDataSync.publish(key, {'IsFavorite': false});
      await tester.pump();
      expect(vm.filteredChannels.single.id, 'ch1');
      expect(station('Channel 1'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 550));
      await finger.up();
      await tester.pump();
      verifyNever(() => api.unmarkFavorite(any()));
      verifyNever(() => api.markFavorite(any()));
      await tester.longPress(station('Channel 1'));
      await tester.pump();
      verify(() => api.unmarkFavorite('ch1')).called(1);
    });
  }

  testWidgets('Sports Retry focuses and previews the newly inserted first station', (tester) async {
    useTvLayout();
    channelCount = 2;
    stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
    final release = Completer<void>();
    var retrying = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((call) async {
      final ids = (call.namedArguments[#channelIds] as List).cast<String>();
      final sports = call.namedArguments[#isSports] == true;
      if (sports && retrying) await release.future;
      return {
        'Items': [
          for (final id in ids)
            if (!sports || retrying || id == 'ch1') ..._programsFor(id, sports: true),
        ],
        if (sports && !retrying && ids.contains('ch0')) 'FailedChannelIds': ['ch0'],
      };
    });
    await pumpGuide(tester, initialFilter: (GuideFilter.sports, null));
    final vm = guideModel(tester);
    expect(vm.filteredChannels.single.id, 'ch1');
    expect(vm.hasFailedCategoryListings, isTrue);
    await focusGuideNode(tester, 'GuideCategoryRetry');
    retrying = true;
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    expect(vm.retryingCategoryListings, isTrue);
    release.complete();
    await _pumpFrames(tester);

    expect(vm.filteredChannels.first.id, 'ch0');
    expect(_focusedLabel(), 'GuideChannel:0');
    expect(tester.widget<EpgHeroPreview>(find.byType(EpgHeroPreview)).title, 'Channel 0');
  });


  testWidgets('category Retry retains focus when paging completes', (tester) async {
    useTvLayout();
    channelCount = 2;
    final issued = Completer<void>(), release = Completer<void>();
    var hold = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      final ids = (inv.namedArguments[#channelIds] as List).cast<String>();
      final category = inv.namedArguments[#isSports] == true;
      if (hold && category) {
        if (!issued.isCompleted) issued.complete();
        await release.future;
      }
      return {
        'Items': [
          for (final id in ids)
            if (!category || id == 'ch0') ..._programsFor(id, sports: true),
        ],
        if (category && ids.contains('ch1')) 'FailedChannelIds': ['ch1'],
      };
    });
    await pumpGuide(tester);
    final vm = guideModel(tester)..setFilter(GuideFilter.sports);
    await _pumpFrames(tester);
    expect(vm.hasFailedCategoryListings, isTrue);
    final last = _cellIndexForRow(0, vm.guideWindow.inMinutes - 1);
    final nextStart = vm.windowStart.add(const Duration(minutes: 30));
    await focusGuideNode(tester, 'GuideProgramRow0:$last');
    hold = true;
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
    expect(issued.isCompleted, isTrue);
    await focusGuideNode(tester, 'GuideCategoryRetry');
    expect(_focusedLabel(), 'GuideCategoryRetry');
    release.complete();
    await _pumpFrames(tester);
    expect(vm.windowStart, nextStart);
    expect(vm.hasFailedCategoryListings, isTrue);
    expect(_focusedLabel(), 'GuideCategoryRetry');
  });

  testWidgets('a searched channel keeps its group when the playback guide opens', (
    tester,
  ) async {
    useTvLayout();
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.both,
    );
    stubGroups(const ChannelGroupLineup({
        'ch1': {'Local'},
        'ch46': {'Local'},
        'ch47': {'Local'},
      }));
    late List<GuideChannel> lineup;
    String? picked;
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const LiveTvGuideScreen()),
        GoRoute(
          path: Destinations.liveTvPlayer,
          builder: (_, s) {
            lineup = (s.extra as Map)['channels'] as List<GuideChannel>;
            final current = lineup[(s.extra as Map)['startIndex'] as int];
            expect(current.id, 'ch47');
            return Material(
              child: LiveTvGuideScreen(
                miniPlayerMode: true,
                embedded: true,
                currentChannel: current,
                initialFilter:
                    (s.extra as Map)['guideFilter'] as GuideFilterChoice,
                onChannelSelected: (id, currentLineup) {
                  expect(currentLineup.filter, (GuideFilter.all, 'Local'));
                  expect(currentLineup.channels.map((c) => c.id), [
                    'ch1', 'ch46', 'ch47',
                  ]);
                  picked = id;
                },
                onClose: () {},
              ),
            );
          },
        ),
      ],
    );
    await pumpRoutedGuide(tester, const Size(900, 700), router);
    await tapAndPump(tester, find.byTooltip('Filters'));
    await tapAndPump(tester, pickerOption('Local'));
    // The TV field's internal TextField is read-only outside its keyboard.
    // The TV keyboard commits text through the LocalSearchField controller.
    tester.widget<LocalSearchField>(
      find.byType(LocalSearchField),
    ).controller.text = 'Channel 47';
    await _pumpFrames(tester);
    expect(
      tester.widgetList<EpgChannelCell>(find.byType(EpgChannelCell))
          .map((channel) => channel.name),
      ['Channel 47'],
    );
    await focusGuideNode(tester, 'GuideChannel:0');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.enter);
    expect(lineup.map((channel) => channel.id), ['ch1', 'ch46', 'ch47']);
    final playbackGuide = find.byWidgetPredicate(
      (widget) => widget is LiveTvGuideScreen && widget.miniPlayerMode,
    );
    expect(
      tester.widgetList<EpgChannelCell>(
        find.descendant(of: playbackGuide, matching: find.byType(EpgChannelCell)),
      ).map((channel) => channel.name),
      ['Channel 1', 'Channel 46', 'Channel 47'],
    );
    expect(_focusedLabel(), 'GuideChannel:2');
    expect(picked, isNull);
    await tapAndPump(tester, find.byWidgetPredicate((w) => w is EpgChannelCell && w.name == 'Channel 46'));
    expect(picked, 'ch46');
  });

  for (final layout in [InterfaceLayout.phone, InterfaceLayout.tv]) {
    testWidgets('the ${layout.name} playback guide reopens in Sports', (
      tester,
    ) async {
      PlatformDetection.setInterfaceLayout(layout);
      addTearDown(
        () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
      );
      channelCount = 4;
      stubGroups(const ChannelGroupLineup({
        'ch1': {'Sports'},
        'ch2': {'Sports'},
        'ch3': {'News'},
      }));
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvCategoryDisplay,
        LiveTvCategoryDisplay.both,
      );
      await pumpGuide(
        tester,
        miniPlayerMode: true,
        embedded: layout == InterfaceLayout.phone,
        currentChannel: GuideChannel.fromRawItem(_channelRaw(2)),
        initialFilter: (GuideFilter.all, 'Sports'),
        surface: layout == InterfaceLayout.phone
            ? const Size(900, 430)
            : const Size(960, 640),
      );
      final vm = guideModel(tester);
      expect(vm.selectedGroup, 'Sports');
      expect(vm.filteredChannels.map((c) => c.id), ['ch1', 'ch2']);
      expect(_focusedLabel(), 'GuideChannel:1');
    });
  }

  testWidgets('a reopened Sports Guide focuses the playing station beyond its first page', (tester) async {
    useTvLayout();
    channelCount = 251;
    stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
    final requests = <List<String>>[];
    when(() => _guideRequest(liveTvApi)).thenAnswer((call) async {
      final ids = (call.namedArguments[#channelIds] as List).cast<String>();
      if (call.namedArguments[#isSports] != true) return {'Items': []};
      requests.add(ids);
      return {'Items': [for (final id in ids) _programsFor(id, sports: true).first]};
    });
    await pumpGuide(
      tester,
      miniPlayerMode: true,
      currentChannel: GuideChannel.fromRawItem(_channelRaw(250)),
      initialFilter: (GuideFilter.sports, null),
    );

    expect(requests.first, isNot(contains('ch250')));
    expect(requests.any((ids) => ids.length == 1 && ids.single == 'ch250'), isTrue);
    final rows = guideModel(tester).filteredChannels;
    final index = rows.indexWhere((channel) => channel.id == 'ch250');
    expect(index, greaterThan(0));
    expect(_focusedLabel(), 'GuideChannel:$index');
  });

  for (final lookupFinishesFirst in [false, true]) {
    testWidgets('Sports mini Guide restores after reload (lookup first: $lookupFinishesFirst)', (tester) async {
      useTvLayout();
      channelCount = 251;
      stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
      var now = DateTime(2026, 9, 11, 10, 10);
      final firstLookup = Completer<void>();
      var targetedRequests = 0;
      when(() => _guideRequest(liveTvApi)).thenAnswer((call) async {
        final ids = (call.namedArguments[#channelIds] as List).cast<String>();
        if (call.namedArguments[#isSports] != true) return {'Items': []};
        final original = ids.length == 1 && ids.single == 'ch250' && ++targetedRequests == 1;
        final listings = [for (final id in ids)
          if (id == 'ch250')
            {..._programsFor(id, sports: true).first, 'Id': original ? 'old-station' : 'reloaded-station'}
          else
            _programsFor(id, sports: true).first,
        ];
        if (original) await firstLookup.future;
        return {'Items': listings};
      });
      await pumpGuide(
        tester,
        now: () => now,
        miniPlayerMode: true,
        currentChannel: GuideChannel.fromRawItem(_channelRaw(250)),
        initialFilter: (GuideFilter.sports, null),
      );
      expect(targetedRequests, 1);
      final vm = guideModel(tester);
      final waitingLineup = Completer<Map<String, dynamic>>();
      when(() => _channelsRequest(liveTvApi)).thenAnswer((_) => waitingLineup.future);
      clearInteractions(liveTvApi);
      now = now.add(const Duration(minutes: 31));
      _fixtureWindowStart = guideLeftEdge(now);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pumpFrames(tester);
      verify(() => _channelsRequest(liveTvApi)).called(1);
      expect(vm.state, GuideState.loading);

      if (lookupFinishesFirst) {
        firstLookup.complete();
        await _pumpFrames(tester);
        expect(vm.state, GuideState.loading);
      }
      waitingLineup.complete({'Items': [for (var i = 0; i < channelCount; i++) _channelRaw(i)]});
      await _pumpFrames(tester);
      expect(vm.state, GuideState.ready);
      if (!lookupFinishesFirst) {
        expect(targetedRequests, 1);
        firstLookup.complete();
        await _pumpFrames(tester);
      }
      expect(targetedRequests, 2);
      final index = vm.filteredChannels.indexWhere((channel) => channel.id == 'ch250');
      expect(index, greaterThan(0));
      expect(vm.programsForChannel('ch250').single.id, 'reloaded-station');
      expect(_focusedLabel(), 'GuideChannel:$index');
    });
  }

  testWidgets('the mini Guide follows the playing station when its row moves during the jump', (tester) async {
    useTvLayout();
    channelCount = 251;
    stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
    final lookup = Completer<void>();
    var lookupStarted = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((call) async {
      final ids = (call.namedArguments[#channelIds] as List).cast<String>();
      if (call.namedArguments[#isSports] != true) return {'Items': []};
      if (ids.length == 1 && ids.single == 'ch250') {
        lookupStarted = true;
        await lookup.future;
      }
      return {'Items': [for (final id in ids) _programsFor(id, sports: true).first]};
    });
    await pumpGuide(
      tester,
      miniPlayerMode: true,
      currentChannel: GuideChannel.fromRawItem(_channelRaw(250)),
      initialFilter: (GuideFilter.sports, null),
    );
    expect(lookupStarted, isTrue);
    final vm = guideModel(tester);
    final position = Scrollable.of(tester.element(find.byType(EpgChannelCell).first)).position;
    int? originalRow;
    void reorderDuringJump() {
      position.removeListener(reorderDuringJump);
      originalRow = vm.filteredChannels.indexWhere((channel) => channel.id == 'ch250');
      scheduleMicrotask(() => vm.setSortBy(ChannelSortBy.name));
    }

    position.addListener(reorderDuringJump);
    lookup.complete();
    await _pumpFrames(tester);

    final row = vm.filteredChannels.indexWhere((channel) => channel.id == 'ch250');
    expect(originalRow, greaterThan(0));
    expect(row, isNot(originalRow));
    expect(_focusedLabel(), 'GuideChannel:$row');
  });

  testWidgets('the Sports playback Guide restores its off-page station after Recordings', (tester) async {
    useTvLayout();
    final openedAt = DateTime(2026, 9, 11, 10, 10);
    _fixtureWindowStart = guideLeftEdge(openedAt);
    channelCount = 251;
    stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
    final lookup = Completer<void>();
    var lookupStarted = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((call) async {
      final ids = (call.namedArguments[#channelIds] as List).cast<String>();
      if (call.namedArguments[#isSports] != true) return {'Items': []};
      if (ids.length == 1 && ids.single == 'ch250') {
        lookupStarted = true;
        await lookup.future;
      }
      return {'Items': [for (final id in ids) _programsFor(id, sports: true).first]};
    });
    final recordingsFocus = FocusNode(debugLabel: 'Recordings');
    addTearDown(recordingsFocus.dispose);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => const Scaffold(body: Text('Player host'))),
      GoRoute(
        path: Destinations.liveTvRecordings,
        builder: (_, _) => Scaffold(
          body: Focus(focusNode: recordingsFocus, autofocus: true, child: const Text('Recordings route')),
        ),
      ),
    ]);
    await pumpRoutedGuide(tester, const Size(900, 700), router);
    final host = tester.element(find.text('Player host'));
    unawaited(Navigator.of(host).push<void>(MaterialPageRoute(builder: (_) => LiveTvGuideScreen(
      now: () => openedAt,
      miniPlayerMode: true,
      currentChannel: GuideChannel.fromRawItem(_channelRaw(250)),
      initialFilter: (GuideFilter.sports, null),
    ))));
    await _pumpFrames(tester);
    expect(lookupStarted, isTrue);
    final vm = guideModel(tester);
    await focusGuideNode(tester, 'GuideMiniPlayer');
    await tester.sendKeyEvent(LogicalKeyboardKey.dvr, physicalKey: PhysicalKeyboardKey.keyR);
    await _pumpFrames(tester);
    expect(find.text('Recordings route').hitTestable(), findsOneWidget);
    expect(recordingsFocus.hasPrimaryFocus, isTrue);

    lookup.complete();
    await _pumpFrames(tester);
    expect(vm.filteredChannels.indexWhere((channel) => channel.id == 'ch250'), greaterThan(0));
    expect(vm.nowNextForChannel('ch250').now, isNotNull);
    expect(recordingsFocus.hasPrimaryFocus, isTrue);

    Navigator.of(tester.element(find.text('Recordings route'))).pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await _pumpFrames(tester);
    expect(find.text('Recordings route'), findsNothing);
    final row = vm.filteredChannels.indexWhere((channel) => channel.id == 'ch250');
    expect(row, greaterThan(0));
    expect(_focusedLabel(), 'GuideChannel:$row');
  });

  Future<void> checkSportsFocusDuringLookup(
    WidgetTester tester, {
    bool resize = false,
    bool tab = false,
  }) async {
    useTvLayout();
    channelCount = 251;
    stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
    final originalLookup = Completer<void>();
    var targetedRequests = 0;
    when(() => _guideRequest(liveTvApi)).thenAnswer((call) async {
      final ids = (call.namedArguments[#channelIds] as List).cast<String>();
      if (call.namedArguments[#isSports] != true) return {'Items': []};
      if (ids.length == 1 && ids.single == 'ch250' && ++targetedRequests == 1) {
        await originalLookup.future;
      }
      return {'Items': [for (final id in ids) _programsFor(id, sports: true).first]};
    });
    await pumpGuide(
      tester,
      miniPlayerMode: true,
      currentChannel: GuideChannel.fromRawItem(_channelRaw(250)),
      initialFilter: (GuideFilter.sports, null),
    );
    expect(targetedRequests, 1);
    final vm = guideModel(tester);
    var expectedFocus = 'GuideChannel:0';
    if (resize) {
      final originalWidth = vm.guideWindow;
      tester.view.physicalSize = const Size(1800, 700);
      await _pumpFrames(tester);
      expect(vm.guideWindow, isNot(originalWidth));
    } else if (tab) {
      expectedFocus = 'GuideProgramRow0:0';
      await focusGuideNode(tester, 'GuideChannel:0');
      await expectFocusAfter(tester, LogicalKeyboardKey.tab, expectedFocus);
    } else {
      await focusGuideNode(tester, 'GuideMiniPlayer');
      await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideChannel:0');
    }
    originalLookup.complete();
    await _pumpFrames(tester);

    expect(targetedRequests, resize ? 2 : 1);
    final index = vm.filteredChannels.indexWhere((channel) => channel.id == 'ch250');
    expect(index, greaterThan(0));
    expect(_focusedLabel(), resize ? 'GuideChannel:$index' : expectedFocus);
  }

  testWidgets('the Sports playback Guide restores its station after a resize during lookup',
      (tester) => checkSportsFocusDuringLookup(tester, resize: true));
  testWidgets('Down from the mini player keeps the chosen station after a Sports lookup',
      (tester) => checkSportsFocusDuringLookup(tester));

  testWidgets('Tab keeps the chosen mini Guide program while the Sports lookup finishes',
      (tester) => checkSportsFocusDuringLookup(tester, tab: true));

  Future<void> checkSportsRetryFocus(WidgetTester tester, {required bool compactSearch}) async {
    useLayout(InterfaceLayout.phone);
    channelCount = 35;
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.epgMobileView, compactSearch ? EpgMobileView.grid : EpgMobileView.list);
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      final ids = (inv.namedArguments[#channelIds] as List).cast<String>();
      if (inv.namedArguments[#isSports] != true) return {'Items': []};
      return {
        'Items': [
          for (final id in ids)
            if (id != 'ch34') ..._programsFor(id, sports: true),
        ],
        if (ids.contains('ch34')) 'FailedChannelIds': ['ch34'],
      };
    });
    await pumpGuide(tester, surface: phone, initialFilter: (GuideFilter.sports, null));
    if (compactSearch) {
      await focusGuideNode(tester, 'GuideChannel:0');
      await tester.tap(find.byType(TextField));
      tester.view.viewInsets = FakeViewPadding(bottom: phone.height - 170);
      await _pumpFrames(tester);
    }
    final firstCard = find.widgetWithText(compactSearch ? ListTile : EpgNowNextCard, 'Channel 0');
    expect(firstCard.hitTestable(), findsOneWidget);
    if (compactSearch) {
      final results = find.byWidgetPredicate(
        (widget) => widget is Scrollable && widget.axisDirection == AxisDirection.down,
      );
      final label = AppLocalizations.of(tester.element(firstCard)).retryMissingGuideListings;
      await tester.scrollUntilVisible(find.text(label), 420, scrollable: results);
    } else {
      await tester.drag(firstCard, const Offset(0, -1800));
    }
    await _pumpFrames(tester);
    expect(firstCard, findsNothing);

    await focusGuideNode(tester, 'GuideCategoryRetry');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideChannel:0');
    expect(firstCard.hitTestable(), findsOneWidget);
  }

  for (final compactSearch in [false, true]) {
    final view = compactSearch ? 'compact search' : 'Now/Next';
    testWidgets('Down from Sports Retry brings the first $view station back into view',
        (tester) => checkSportsRetryFocus(tester, compactSearch: compactSearch));
  }

  testWidgets('Select on a guide card Retry refreshes listings in the current grid', (tester) async {
    channelCount = 2;
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.epgMobileView, EpgMobileView.list);
    final requests = <List<String>>[];
    final firstRetry = Completer<void>();
    var canRetry = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      final ids = (inv.namedArguments[#channelIds] as List).cast<String>();
      requests.add(ids);
      if (canRetry && !firstRetry.isCompleted) {
        await firstRetry.future;
        throw TimeoutException('Listings unavailable');
      }
      if (canRetry) return {'Items': ids.expand(_programsFor).toList()};
      return {'Items': _programsFor('ch1'), 'FailedChannelIds': ['ch0']};
    });
    await pumpGuide(tester, surface: phone);
    canRetry = true;
    final retry = find.descendant(of: find.byType(EpgNowNextCard), matching: find.text('Retry'));
    final node = Focus.of(tester.element(retry));
    final api = _MockUserLibrary();
    when(() => client.userLibraryApi).thenReturn(api);
    when(() => api.markFavorite('ch0')).thenAnswer((_) async {});
    await focusGuideNode(tester, 'GuideChannel:0');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await _pumpFrames(tester);
    expect(node.hasPrimaryFocus, isTrue);
    await tester.pump(const Duration(milliseconds: 550));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
    await _pumpFrames(tester);
    verifyNever(() => api.markFavorite('ch0'));
    requests.clear();
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    expect(requests, [['ch0', 'ch1']]);
    firstRetry.complete();
    await _pumpFrames(tester);
    final retryAgain = Focus.of(tester.element(retry));
    expect(retryAgain.hasPrimaryFocus || _focusedLabel() == 'GuideChannel:0', isTrue);
    if (!retryAgain.hasPrimaryFocus) await _sendKeyAndPump(tester, LogicalKeyboardKey.tab);
    expect(retryAgain.hasPrimaryFocus, isTrue);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    expect(requests, [['ch0', 'ch1'], ['ch0', 'ch1']]);
    expect(retry, findsNothing);
  });

  testWidgets('holding Retry on a Now/Next card does not favorite the station', (tester) async {
    useLayout(InterfaceLayout.phone);
    channelCount = 1;
    await GetIt.instance<UserPreferences>().set(UserPreferences.epgMobileView, EpgMobileView.list);
    final api = _MockUserLibrary();
    when(() => client.userLibraryApi).thenReturn(api);
    when(() => api.markFavorite('ch0')).thenAnswer((_) async {});
    when(() => _guideRequest(liveTvApi)).thenAnswer((_) async => {
      'Items': [], 'FailedChannelIds': ['ch0'],
    });
    await pumpGuide(tester, surface: phone);
    final card = find.byType(EpgNowNextCard);
    final retry = find.descendant(of: card, matching: find.text('Retry'));
    when(() => _guideRequest(liveTvApi)).thenAnswer((_) async => {'Items': _programsFor('ch0')});

    await tester.longPress(retry);
    await _pumpFrames(tester);
    verifyNever(() => api.markFavorite('ch0'));
    expect(retry, findsNothing);

    await tester.longPress(find.descendant(of: card, matching: find.text('Channel 0')));
    await _pumpFrames(tester);
    verify(() => api.markFavorite('ch0')).called(1);
  });

  testWidgets('a keyboard Retry recovers two rows and keeps its Now/Next card focused', (tester) async {
    useLayout(InterfaceLayout.phone);
    channelCount = 3;
    final reply = Completer<Map<String, dynamic>>();
    var canRetry = false;
    final retryRequests = <List<String>>[];
    when(() => _guideRequest(liveTvApi)).thenAnswer((call) async {
      final ids = (call.namedArguments[#channelIds] as List).cast<String>();
      if (canRetry) {
        retryRequests.add(ids);
        return reply.future;
      }
      return {'Items': _programsFor('ch1'), 'FailedChannelIds': ['ch0', 'ch2']};
    });
    await pumpGuide(tester, surface: phone);
    canRetry = true;
    final retry = find.descendant(of: find.byType(EpgNowNextCard), matching: find.text('Retry')).first;
    final vm = guideModel(tester);
    final cached = vm.programsForChannel('ch1').map((program) => program.id).toList();
    expect(cached, isNotEmpty);
    await focusGuideNode(tester, 'GuideChannel:1');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(Focus.of(tester.element(retry)).hasPrimaryFocus, isTrue);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    final duringRetry = _focusedLabel();
    expect(retryRequests, [['ch0', 'ch1', 'ch2']]);
    expect(vm.loadStateFor('ch0'), GuideChannelLoadState.loading);
    expect(vm.loadStateFor('ch2'), GuideChannelLoadState.loading);
    expect(vm.programsForChannel('ch1').map((program) => program.id), cached);
    reply.complete({
      'Items': [..._programsFor('ch0'), ..._programsFor('ch2')],
      'FailedChannelIds': ['ch1'],
    });
    await _pumpFrames(tester);
    expect(vm.loadStateFor('ch0'), GuideChannelLoadState.loaded);
    expect(vm.loadStateFor('ch2'), GuideChannelLoadState.loaded);
    expect(vm.programsForChannel('ch1').map((program) => program.id), cached);
    expect(duringRetry, 'GuideChannel:0');
    expect(_focusedLabel(), 'GuideChannel:0');
  });

  testWidgets('Now/Next keeps the focused station through two lineup changes', (tester) async {
    channelCount = 140;
    await GetIt.instance<UserPreferences>().set(UserPreferences.epgMobileView, EpgMobileView.list);
    await pumpGuide(tester, surface: phone);
    final vm = guideModel(tester);
    vm.setChannelQuery('Channel 2');
    await _pumpFrames(tester);
    expect(vm.filteredChannels.first.id, 'ch2');
    await focusGuideNode(tester, 'GuideChannel:0');

    vm.setChannelQuery('');
    await tester.pump(); // Reveal the station in number order before focus is restored.
    expect(vm.filteredChannels[2].id, 'ch2');
    vm.setSortBy(ChannelSortBy.name);
    final index = vm.filteredChannels.indexWhere((c) => c.id == 'ch2');
    expect(index, greaterThan(20));
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:$index');
    expect(find.text('Channel 2').hitTestable(), findsOneWidget);
  });

  for (final style in [KeyboardStyle.native, KeyboardStyle.docked]) {
    testWidgets('TV channel search keeps its ${style.name} keyboard open when groups arrive', (tester) async {
      useTvLayout();
      final prefs = GetIt.instance<UserPreferences>();
      await prefs.set(UserPreferences.keyboardStyle, style);
      await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.both);
      final groups = Completer<ChannelGroupLineup>();
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer((_) => groups.future);
      await pumpGuide(tester);
      await focusGuideNode(tester, 'GuideSearch');
      await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
      final controller = tester.widget<LocalSearchField>(find.byType(LocalSearchField)).controller;

      if (style == KeyboardStyle.native) {
        tester.testTextInput.enterText('4');
      } else {
        await tester.sendKeyEvent(LogicalKeyboardKey.digit4, character: '4');
      }
      await tester.pump();
      expect(controller.text, '4');
      groups.complete(const ChannelGroupLineup({'ch1': {'Sports'}}));
      await _pumpFrames(tester);
      expect(guideModel(tester).availableGroups, contains('Sports'));
      expect(CustomTVTextField.isKeyboardVisibleNotifier.value, isTrue);
      expect(controller.text, '4');

      if (style == KeyboardStyle.native) {
        tester.testTextInput.enterText('47');
      } else {
        await tester.sendKeyEvent(LogicalKeyboardKey.digit7, character: '7');
      }
      await _pumpFrames(tester);
      expect(guideModel(tester).filteredChannels.map((c) => c.id), unorderedEquals(['ch46', 'ch47']));
    });
  }

  testWidgets('a narrow desktop guide keeps search and Recordings clickable', (tester) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.desktop);
    addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
    var opened = 0;
    await pumpGuide(tester, surface: const Size(240, 600), onOpenRecordings: () async { opened++; });
    final search = find.byType(TextField);
    await tester.tap(search);
    await tester.pump();
    expect(tester.widget<TextField>(search).focusNode!.hasFocus, isTrue);
    tester.testTextInput.enterText('Channel 5');
    await _pumpFrames(tester);
    expect(guideModel(tester).filteredChannels.first.name, 'Channel 5');
    await tapAndPump(tester, find.byTooltip('Recordings'));
    expect(opened, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile filter picker changes the visible channel group', (
    tester,
  ) async {
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.both,
    );
    await prefs.set(UserPreferences.epgMobileView, EpgMobileView.list);
    stubGroups(const ChannelGroupLineup({
        'ch1': {'Sports'},
        'ch47': {'US | PRIME'},
      }));
    await pumpGuide(tester, surface: phone);
    await tester.enterText(find.byType(TextField), 'Channel 4');
    await tester.pump(const Duration(milliseconds: 220));
    await _pumpFrames(tester);
    expect(guideModel(tester).filteredChannels.map((c) => c.id),
        unorderedEquals(['ch4', for (var i = 40; i <= 47; i++) 'ch$i']));

    await tapAndPump(tester, find.byTooltip('Filters'));
    expect(picker, findsOneWidget);
    expect(tester.getSize(picker).width, 390);
    Navigator.of(tester.element(picker)).pop();
    await _pumpFrames(tester);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    expect(guideModel(tester).filteredChannels.length, channelCount);
    await tapAndPump(tester, find.byTooltip('Filters'));
    await tapAndPump(tester, pickerOption('US | PRIME'));
    expect(picker, findsNothing);
    expect(find.text('Channel 47'), findsOneWidget);
  });

  testWidgets('closing Browse reveals a cached row that was scrolled out of view', (tester) async {
    useTvLayout();
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.groups);
    stubGroups(const ChannelGroupLineup({'ch0': {'Local'}}));
    await pumpGuide(tester);
    await focusGuideNode(tester, 'GuideChannel:0');
    final first = _nodeLabelled(tester, 'GuideChannel:0');
    final row = find.byWidgetPredicate((w) => w is EpgChannelCell && w.name == 'Channel 0');
    final grid = Scrollable.of(tester.element(find.byType(EpgProgramCell).first), axis: Axis.vertical);
    grid.position.jumpTo(tester.getSize(row).height * 1.5);
    await _pumpFrames(tester);
    expect(first.context?.mounted, isTrue);
    expect(row.hitTestable(), findsNothing);

    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
    expect(picker, findsOneWidget);
    Navigator.of(tester.element(picker)).pop();
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:0');
    expect(row.hitTestable(), findsOneWidget);
  });

  testWidgets('closing Browse restores the offscreen Now/Next station', (tester) async {
    useLayout(InterfaceLayout.phone);
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.both);
    await prefs.set(UserPreferences.epgMobileView, EpgMobileView.list);
    stubGroups(const ChannelGroupLineup({'ch47': {'Local'}}));
    await pumpGuide(tester, surface: phone);
    await tester.enterText(find.byType(TextField), 'Channel 47');
    await tester.pump(const Duration(milliseconds: 250));
    await _pumpFrames(tester);
    await focusGuideNode(tester, 'GuideChannel:0');
    final cardName = find.descendant(of: find.byType(EpgNowNextCard), matching: find.text('Channel 47')).hitTestable();
    expect(cardName, findsOneWidget);
    await tapAndPump(tester, find.byTooltip('Filters'));
    Navigator.of(tester.element(picker)).pop();
    await _pumpFrames(tester);
    expect(cardName, findsOneWidget);
    expect(_focusedLabel(), 'GuideChannel:47');
  });

  testWidgets('closing Browse waits for a cached Sports station to remount', (tester) async {
    useTvLayout();
    channelCount = 201;
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.both);
    stubGroups(const ChannelGroupLineup({'ch0': {'Local'}}, programmeCategories: {'sports'}));
    final pending = Completer<void>();
    var holdTail = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      final ids = (inv.namedArguments[#channelIds] as List).cast<String>();
      if (holdTail && ids.contains('ch200')) await pending.future;
      return {'Items': [for (final id in ids) _programsFor(id, sports: true).first]};
    });
    await pumpGuide(tester, initialFilter: (GuideFilter.sports, null));
    final vm = guideModel(tester);
    expect(vm.hasMorePrograms, isTrue);
    await focusGuideNode(tester, 'GuideSearch');
    tester.widget<LocalSearchField>(find.byType(LocalSearchField)).controller.text = 'Channel 47';
    await _pumpFrames(tester);
    expect(vm.filteredChannels.single.id, 'ch47');
    await focusGuideNode(tester, 'GuideChannel:0');

    holdTail = true;
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
    expect(picker, findsOneWidget);
    expect(vm.state, GuideState.loading);
    expect(vm.filteredChannels[47].id, 'ch47');
    Navigator.of(tester.element(picker)).pop();
    await _pumpFrames(tester);
    expect(vm.state, GuideState.loading);

    pending.complete();
    await _pumpFrames(tester);
    expect(vm.state, GuideState.ready);
    expect(_focusedLabel(), 'GuideChannel:47');
  });

  Future<void> checkShortSportsSwipe(
    WidgetTester tester,
    EpgMobileView view,
    Type rowType, {
    bool compactSearch = false,
  }) async {
    useLayout(InterfaceLayout.phone);
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.both);
    await prefs.set(UserPreferences.epgMobileView, view);
    channelCount = 1001;
    stubGroups(const ChannelGroupLineup({'ch0': {'Local'}}, programmeCategories: {'sports'}));
    final pending = Completer<void>();
    var enteredHeldPage = false;
    final laterPages = <String>[];
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      final ids = (inv.namedArguments[#channelIds] as List).cast<String>();
      if (inv.namedArguments[#isSports] != true) return {'Items': []};
      if (ids.contains('ch400')) {
        enteredHeldPage = true;
        await pending.future;
      }
      for (final id in ['ch600', 'ch800']) {
        if (ids.contains(id)) laterPages.add(id);
      }
      if (ids.contains('ch200') || ids.contains('ch400')) throw TimeoutException('listings');
      return {'Items': [
        for (final id in ['ch0', 'ch800'])
          if (ids.contains(id)) ..._programsFor(id, sports: true),
      ]};
    });
    await pumpGuide(tester, surface: phone);
    final vm = guideModel(tester);
    vm.setFilter(GuideFilter.sports);
    await _pumpFrames(tester);
    await focusGuideNode(tester, 'GuideChannel:0');
    await tapAndPump(tester, find.byTooltip('Filters'));
    Navigator.of(tester.element(picker)).pop();
    await _pumpFrames(tester);
    expect(enteredHeldPage, isTrue);
    pending.complete();
    await _pumpFrames(tester);
    expect(vm.filteredChannels.map((c) => c.id), ['ch0']);
    expect(vm.hasMorePrograms, isTrue);
    if (compactSearch) {
      await tester.tap(find.byType(TextField));
      tester.view.viewInsets = FakeViewPadding(bottom: phone.height - 170);
      await _pumpFrames(tester);
    }
    expect(laterPages, isEmpty);
    final row = find.byType(rowType).hitTestable().first;
    if (compactSearch) {
      expect(Scrollable.of(tester.element(row)).position.maxScrollExtent, 0);
    }
    await tester.drag(row, const Offset(0, -120));
    await _pumpFrames(tester);
    expect(laterPages, ['ch600', 'ch800']);
    expect(vm.filteredChannels.map((c) => c.id), contains('ch800'));
  }

  for (final (view, rowType) in [
    (EpgMobileView.list, EpgNowNextCard),
    (EpgMobileView.grid, EpgChannelCell),
    (EpgMobileView.grid, EpgProgramCell),
  ]) {
    testWidgets('swiping a short Sports view after closing Browse loads more stations ($rowType)',
        (tester) => checkShortSportsSwipe(tester, view, rowType));
  }

  testWidgets('swiping compact Sports search results loads more stations', (tester) =>
      checkShortSportsSwipe(tester, EpgMobileView.grid, ListTile, compactSearch: true));

  testWidgets('leaving Browse during a stale denied lookup keeps the newer Sports page', (tester) async {
    useTvLayout();
    channelCount = 601;
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.both);
    stubGroups(const ChannelGroupLineup({'ch0': {'Local'}}, programmeCategories: {'sports'}));
    final firstPage = Completer<void>();
    final lookup = Completer<void>();
    var reloading = false;
    var checkingStation = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      final ids = inv.namedArguments[#channelIds] as List<String>;
      if (inv.namedArguments[#isSports] != true) return {'Items': []};
      if (reloading) {
        if (ids.contains('ch0')) await firstPage.future;
        if (ids.contains('ch200')) throw TimeoutException('No listings');
        if (ids.length == 1 && ids.single == 'ch600' && !checkingStation) {
          checkingStation = true;
          await lookup.future;
          final request = RequestOptions();
          throw DioException(
            requestOptions: request,
            response: Response(requestOptions: request, statusCode: 403),
          );
        }
      }
      final matches = reloading ? ['ch0', 'ch400', 'ch600'] : ['ch600'];
      return {'Items': [for (final id in matches.where(ids.contains)) ..._programsFor(id, sports: true)]};
    });
    await pumpGuide(tester, initialFilter: (GuideFilter.sports, null));
    final vm = guideModel(tester);
    expect(vm.filteredChannels.single.id, 'ch600');
    await focusGuideNode(tester, 'GuideChannel:0');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
    expect(picker, findsOneWidget);
    reloading = true;
    final reload = vm.load();
    await _pumpFrames(tester);
    Navigator.of(tester.element(picker)).pop();
    await _pumpFrames(tester);
    firstPage.complete();
    await reload;
    await _pumpFrames(tester);
    expect(checkingStation, isTrue);
    expect(_focusedLabel(), 'GuideBrowse');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowDown);
    final focusAfterNavigation = FocusManager.instance.primaryFocus;
    expect(focusAfterNavigation?.debugLabel, 'GuideWindowBar:0');
    expect(vm.filteredChannels.map((c) => c.id), ['ch0', 'ch400', 'ch600']);
    expect(vm.listingsAccessDenied, isFalse);
    lookup.complete();
    await _pumpFrames(tester);
    expect(vm.state, GuideState.ready);
    expect(vm.listingsAccessDenied, isFalse);
    expect(vm.filteredChannels.map((c) => c.id), ['ch0', 'ch400', 'ch600']);
    expect(FocusManager.instance.primaryFocus, same(focusAfterNavigation));
  });

  testWidgets('closing Browse after the last group disappears restores the station', (tester) async {
    useTvLayout();
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.both);
    stubGroups(const ChannelGroupLineup({'ch3': {'Local'}}));
    var clock = DateTime(2026, 9, 11, 10, 10);
    await pumpGuide(tester, now: () => clock);
    final vm = guideModel(tester);
    await focusGuideNode(tester, 'GuideChannel:3');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
    expect(picker, findsOneWidget);

    stubGroups(const ChannelGroupLineup({}));
    when(() => _channelsRequest(liveTvApi)).thenAnswer((_) async => {
      'Items': [
        for (var i = 0; i < channelCount; i++)
          if (i == 3) {..._channelRaw(i), 'ChannelNumber': '101'} else _channelRaw(i),
      ],
    });
    clock = clock.add(const Duration(minutes: 31));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _pumpFrames(tester);
    expect(vm.availableGroups, isEmpty);
    final target = vm.filteredChannels.indexWhere((channel) => channel.id == 'ch3');
    expect(target, greaterThan(3));
    Navigator.of(tester.element(picker)).pop();
    await _pumpFrames(tester);

    expect(picker, findsNothing);
    expect(_focusedLabel(), 'GuideChannel:$target');
  });

  testWidgets('closing Browse restores the card selected after a lineup change', (tester) async {
    useLayout(InterfaceLayout.phone);
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.both);
    await prefs.set(UserPreferences.epgMobileView, EpgMobileView.list);
    stubGroups(const ChannelGroupLineup({'ch3': {'Local'}}));
    await pumpGuide(tester, surface: phone);
    final vm = guideModel(tester);
    vm.setChannelQuery('Channel 2');
    await _pumpFrames(tester);
    await focusGuideNode(tester, 'GuideChannel:0');
    vm.setChannelQuery('');
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:2');
    await focusGuideNode(tester, 'GuideChannel:3');
    await tapAndPump(tester, find.byTooltip('Filters'));
    Navigator.of(tester.element(picker)).pop();
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:3');
  });

  for (final afterFirstFrame in [false, true]) {
    testWidgets('Shift-Tab keeps header focus while rows move (after first frame: $afterFirstFrame)', (tester) async {
      useTvLayout();
      userDataSync.reset();
      addTearDown(userDataSync.reset);
      stubFavoriteChannel(5);
      await openGuideRoute(tester);
      final vm = guideModel(tester);
      vm.setFilter(GuideFilter.favorites);
      await _pumpFrames(tester);
      await focusGuideNode(tester, 'GuideChannel:0');
      expect(vm.filteredChannels.map((station) => station.id), ['ch5']);
      userDataSync.publish(channelFavoriteKey(vm.channelForId('ch1')!.rawData)!, {'IsFavorite': true});
      if (afterFirstFrame) await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.idle();
      final header = FocusManager.instance.primaryFocus;
      expect(header?.debugLabel, startsWith('GuideWindowBar:'));
      await _pumpFrames(tester);
      expect(FocusManager.instance.primaryFocus, same(header));
      expect(vm.filteredChannels.map((station) => station.id), ['ch1', 'ch5']);
    });
  }

  testWidgets('a pending Now Next restore leaves the next card focused after Tab', (tester) async {
    useLayout(InterfaceLayout.phone);
    userDataSync.reset();
    addTearDown(userDataSync.reset);
    channelCount = 3;
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.epgMobileView, EpgMobileView.list);
    await prefs.set(UserPreferences.liveTvChannelSortBy, ChannelSortBy.favoritesFirst);
    await pumpGuide(tester, surface: phone);
    final vm = guideModel(tester);
    expect(vm.filteredChannels.map((channel) => channel.id), ['ch0', 'ch1', 'ch2']);
    await focusGuideNode(tester, 'GuideChannel:0');

    final key = channelFavoriteKey(vm.channelForId('ch1')!.rawData)!;
    userDataSync.publish(key, {'IsFavorite': true});
    expect(vm.filteredChannels.map((channel) => channel.id), ['ch1', 'ch0', 'ch2']);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.idle();
    expect(_focusedLabel(), 'GuideChannel:2');

    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:2');
  });

  testWidgets('leaving a channel cancels a held Select even after focus returns', (tester) async {
    useTvLayout();
    userDataSync.reset();
    addTearDown(userDataSync.reset);
    final prefs = GetIt.instance<UserPreferences>();
    final api = _MockUserLibrary();
    when(() => client.userLibraryApi).thenReturn(api);
    when(() => api.markFavorite('ch0')).thenAnswer((_) async {});
    await pumpGuide(tester);
    await focusGuideNode(tester, 'GuideChannel:0');
    await prefs.set(UserPreferences.liveTvLastChannelId, 'ch4');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 32));
    expect(_focusedLabel(), 'GuideChannel:1');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump(const Duration(milliseconds: 32));
    expect(_focusedLabel(), 'GuideChannel:0');
    await tester.pump(const Duration(milliseconds: 550));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
    await _pumpFrames(tester);
    verifyNever(() => api.markFavorite('ch0'));
    expect(prefs.get(UserPreferences.liveTvLastChannelId), 'ch4');
    expect(_alertDialog, findsNothing);
  });

  testWidgets('a tall keyboard keeps the compact filter picker open without overflow', (tester) async {
    useLayout(InterfaceLayout.phone);
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.groups,
    );
    stubGroups(ChannelGroupLineup({'ch0': {for (var i = 10; i < 60; i++) 'Group $i'}}));
    await pumpGuide(tester, surface: const Size(640, 320), initialFilter: (GuideFilter.all, 'Group 45'));
    await tapAndPump(tester, find.byTooltip('Filters'));
    expect(pickerOption('Group 45').hitTestable(), findsOneWidget);
    expect(pickerOption('Group 10').hitTestable(), findsNothing);
    final field = find.descendant(of: picker, matching: find.byType(TextField));
    await tester.tap(field);
    tester.view.padding = const FakeViewPadding(top: 24);
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    await _pumpFrames(tester);
    expect(tester.takeException(), isNull);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    tester.testTextInput.enterText('Group');
    await _pumpFrames(tester);

    tester.view.viewInsets = const FakeViewPadding();
    await _pumpFrames(tester);
    expect(pickerOption('Group 10').hitTestable(), findsOneWidget);
  });

  testWidgets('filter search stays usable at large text sizes above the keyboard', (tester) async {
    useLayout(InterfaceLayout.phone);
    const surface = Size(640, 320);
    const keyboardHeight = 260.0;
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.groups);
    stubGroups(const ChannelGroupLineup({'ch0': {'Local'}}));
    await pumpGuide(tester, surface: surface);
    await tapAndPump(tester, find.byTooltip('Filters'));
    final field = find.descendant(of: picker, matching: find.byType(TextField));
    await tester.tap(field);
    tester.platformDispatcher.textScaleFactorTestValue = 2.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    tester.view.viewInsets = const FakeViewPadding(bottom: keyboardHeight);
    await _pumpFrames(tester);
    final editable = find.descendant(of: field, matching: find.byType(EditableText));
    await tester.drag(editable.hitTestable(), const Offset(0, -40));
    await _pumpFrames(tester);
    expect(editable.hitTestable(), findsOneWidget);
    expect(tester.getRect(editable).bottom, lessThanOrEqualTo(surface.height - keyboardHeight));
    tester.testTextInput.enterText('Local');
    await _pumpFrames(tester);

    expect(tester.takeException(), isNull);
    final input = tester.widget<TextField>(field);
    expect(input.focusNode!.hasFocus, isTrue);
    expect(input.controller!.text, 'Local');
  });

  testWidgets('picker shows the first matches after a search with no results', (tester) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.groups,
    );
    stubGroups(ChannelGroupLineup({
      'ch0': {for (var i = 10; i < 60; i++) 'Group $i'},
    }));
    await pumpGuide(tester, surface: phone, initialFilter: (GuideFilter.all, 'Group 45'));
    await tapAndPump(tester, find.byTooltip('Filters'));
    expect(pickerOption('Group 45').hitTestable(), findsOneWidget);
    expect(pickerOption('Group 10').hitTestable(), findsNothing);

    final field = find.descendant(of: picker, matching: find.byType(TextField));
    await tester.enterText(field, 'no such group');
    await _pumpFrames(tester);
    expect(pickerOption('No results'), findsOneWidget);
    await tester.enterText(field, 'group');
    await _pumpFrames(tester);
    expect(pickerOption('Group 10').hitTestable(), findsOneWidget);
  });

  testWidgets('holding OK while choosing Favorites does not reopen the TV picker', (tester) async {
    useTvLayout();
    channelCount = 3;
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.groups,
    );
    stubGroups(const ChannelGroupLineup({'ch1': {'Sports'}}));
    await openGuideRoute(tester);
    await focusGuideNode(tester, 'GuideBrowse');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.enter);
    tester.widget<ListTile>(find.widgetWithText(ListTile, 'Favorites')).focusNode!.requestFocus();
    await _pumpFrames(tester);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(picker, findsNothing);
    expect(guideModel(tester).filter, GuideFilter.favorites);
    expect(_focusedLabel(), 'GuideBrowse');

    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
    await _pumpFrames(tester);
    expect(picker, findsNothing);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    expect(picker, findsOneWidget);
  });

  testWidgets('TV picker selects with OK and closes with Right or Android Back', (
    tester,
  ) async {
    useTvLayout();
    channelCount = 3;
    final observer = _DialogBackObserver();
    tester.binding.addObserver(observer);
    addTearDown(() => tester.binding.removeObserver(observer));
    addTearDown(DialogBackSuppressor.newBackPress);
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.groups,
    );
    stubGroups(const ChannelGroupLineup({'ch1': {'Sports'}, 'ch2': {'Sports'}}));
    await openGuideRoute(tester);
    await focusGuideNode(tester, 'GuideChannel:0');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
    expect(picker, findsOneWidget);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowDown);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowDown);
    expect(tester.widget<ListTile>(find.widgetWithText(ListTile, 'Sports')).focusNode!.hasPrimaryFocus, isTrue);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
    expect(picker, findsNothing);
    expect(
      tester.widget<EpgChannelCell>(find.byType(EpgChannelCell).first).name,
      'Channel 1',
    );
    expect(_focusedLabel(), 'GuideChannel:0');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
    expect(picker, findsOneWidget);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
    expect(picker, findsNothing);

    await focusGuideNode(tester, 'GuideBrowse');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.enter);
    tester.widget<ListTile>(find.widgetWithText(ListTile, 'Favorites')).focusNode!.requestFocus();
    await _pumpFrames(tester);
    await tester.sendKeyEvent(
      LogicalKeyboardKey.accept,
      platform: 'windows',
      physicalKey: PhysicalKeyboardKey.enter,
    );
    await _pumpFrames(tester);
    expect(picker, findsNothing);
    expect(guideModel(tester).filter, GuideFilter.favorites);

    for (final apiLevel in [32, 33]) {
      await focusGuideNode(tester, 'GuideBrowse');
      await _sendKeyAndPump(tester, LogicalKeyboardKey.enter);
      expect(picker, findsOneWidget);

      DialogBackSuppressor.newBackPress();
      await tester.sendKeyDownEvent(
        LogicalKeyboardKey.goBack,
        physicalKey: PhysicalKeyboardKey.escape,
      );
      final handledKeyUp = await tester.sendKeyUpEvent(
        LogicalKeyboardKey.goBack,
        physicalKey: PhysicalKeyboardKey.escape,
      );
      final popsBefore = observer.suppressed;
      final sendsPopRoute = apiLevel >= 33 || !handledKeyUp;
      if (sendsPopRoute) await tester.binding.handlePopRoute();
      await _pumpFrames(tester);
      expect(picker, findsNothing);
      expect(observer.suppressed, popsBefore + (sendsPopRoute ? 1 : 0));
      expect(find.byType(LiveTvGuideScreen), findsOneWidget);
    }
  });

  for (final (apiLevel, keyboardHandlesUp, pickerHandlesUp, screensaverHandlesDown) in [
    (32, false, false, false), (32, true, true, false), (32, true, false, false),
    (32, true, false, true),
    (33, false, false, false), (33, true, true, false), (33, false, false, true),
    (null, false, false, false),
  ]) {
    final backSource = apiLevel == null
        ? 'with a system Back only'
        : 'on API $apiLevel (handled releases: $keyboardHandlesUp/$pickerHandlesUp, screensaver: $screensaverHandlesDown)';
    testWidgets('Back dismisses the native search keyboard before the picker $backSource', (tester) async {
      useTvLayout();
      final prefs = GetIt.instance<UserPreferences>();
      await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.groups);
      await prefs.set(UserPreferences.keyboardStyle, KeyboardStyle.native);
      stubGroups(const ChannelGroupLineup({'ch1': {'Local'}}));
      addTearDown(DialogBackSuppressor.newBackPress);
      final screensaver = _IdleScreensaver();
      GetIt.instance.registerSingleton<AccessScheduleService>(
        AccessScheduleService(loadSchedules: (_) async => [], onBlocked: () async {}),
        dispose: (service) => service.dispose(),
      );
      GetIt.instance.registerSingleton<ScreensaverController>(screensaver);
      addTearDown(screensaver.visible.dispose);
      var consumeRelease = keyboardHandlesUp;
      bool handleRelease(KeyEvent event) =>
          consumeRelease && event is KeyUpEvent && event.logicalKey == LogicalKeyboardKey.goBack;
      HardwareKeyboard.instance.addHandler(handleRelease);
      addTearDown(() => HardwareKeyboard.instance.removeHandler(handleRelease));
      final router = GoRouter(
        navigatorKey: apiLevel == null ? appRouter.routerDelegate.navigatorKey : null,
        initialLocation: '/guide',
        routes: [
          GoRoute(path: '/', builder: (_, _) => const SizedBox(), routes: [
            GoRoute(path: 'guide', builder: (_, _) => const LiveTvGuideScreen()),
          ]),
        ],
      );
      await pumpRoutedGuide(tester, const Size(900, 700), router,
          builder: (_, child) => GlobalShortcutScope(child: child!));
      await focusGuideNode(tester, 'GuideBrowse');
      await _sendKeyAndPump(tester, LogicalKeyboardKey.enter);
      final field = find.descendant(of: picker, matching: find.byType(LocalSearchField));
      tester.widget<LocalSearchField>(field).focusNode.requestFocus();
      await _pumpFrames(tester);
      await _sendKeyAndPump(tester, LogicalKeyboardKey.select);
      expect(CustomTVTextField.isKeyboardVisibleNotifier.value, isTrue);

      Future<void> pressBack() async {
        var sendsPopRoute = true;
        if (apiLevel != null) {
          const back = LogicalKeyboardKey.goBack;
          const physical = PhysicalKeyboardKey.escape;
          await tester.sendKeyDownEvent(back, physicalKey: physical);
          await tester.sendKeyRepeatEvent(back, physicalKey: physical);
          final handledUp = await tester.sendKeyUpEvent(back, physicalKey: physical);
          expect(handledUp, consumeRelease);
          sendsPopRoute = apiLevel >= 33 || !handledUp;
        }
        expect(screensaver.interceptNextBack, isFalse);
        if (sendsPopRoute) {
          await tester.binding.handlePopRoute();
          expect(DialogBackSuppressor.consume(), isFalse);
        }
        await _pumpFrames(tester);
      }

      screensaver.interceptNextBack = screensaverHandlesDown;
      await pressBack();
      expect(CustomTVTextField.isKeyboardVisibleNotifier.value, isFalse);
      expect(picker, findsOneWidget);
      if (apiLevel == null) {
        final shortcuts = tester.state(find.byType(GlobalShortcutScope)) as WidgetsBindingObserver;
        expect(await shortcuts.didPopRoute(), isTrue);
        await _pumpFrames(tester);
      } else {
        consumeRelease = pickerHandlesUp;
        await pressBack();
      }
      expect(picker, findsNothing);
      expect(find.byType(LiveTvGuideScreen), findsOneWidget);
    });
  }

  testWidgets('an inactive Guide cancels a pending Select hold', (tester) async {
    useTvLayout();
    userDataSync.reset();
    addTearDown(userDataSync.reset);
    final api = _MockUserLibrary();
    when(() => client.userLibraryApi).thenReturn(api);
    when(() => api.markFavorite('ch0')).thenAnswer((_) async {});
    await pumpGuide(tester);
    await focusGuideNode(tester, 'GuideChannel:0');

    await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
    await tester.pump(const Duration(milliseconds: 100));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump(const Duration(milliseconds: 500));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
    await _pumpFrames(tester);

    verifyNever(() => api.markFavorite('ch0'));
    await focusGuideNode(tester, 'GuideChannel:0');
    await _holdSelect(tester);
    verify(() => api.markFavorite('ch0')).called(1);
  });

  testWidgets('holding Select updates Favorites and rolls back failures', (tester) async {
    useTvLayout();
    userDataSync.reset();
    addTearDown(userDataSync.reset);
    final api = _MockUserLibrary();
    when(() => client.userLibraryApi).thenReturn(api);
    when(() => api.markFavorite('ch0')).thenAnswer((_) async {});
    final removal = Completer<void>();
    when(() => api.unmarkFavorite('ch0')).thenAnswer((_) => removal.future);
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.groups,
    );
    stubGroups(const ChannelGroupLineup({'ch1': {'Local'}}));
    await pumpGuide(tester);
    await focusGuideNode(tester, 'GuideChannel:0');
    bool isFavorite() => tester.widget<EpgChannelCell>(
      find.byType(EpgChannelCell).first,
    ).isFavorite;
    await _holdSelect(tester);
    verify(() => api.markFavorite('ch0')).called(1);
    expect(isFavorite(), isTrue);
    await _holdSelect(tester);
    verify(() => api.unmarkFavorite('ch0')).called(1);
    expect(isFavorite(), isFalse);
    removal.completeError(Exception('offline'));
    await _pumpFrames(tester);
    expect(isFavorite(), isTrue);
    when(() => api.unmarkFavorite('ch0')).thenAnswer((_) async {});
    await tapAndPump(tester, find.byTooltip('Filters'));
    await tapAndPump(tester, pickerOption('Favorites'));
    expect(isFavorite(), isTrue);
    await focusGuideNode(tester, 'GuideChannel:0');
    await _holdSelect(tester);
    expect(find.byType(EpgChannelCell), findsNothing);
    expect(_focusedLabel(), 'GuideBrowse');
  });

  testWidgets('removing the last favorite in the mini Guide focuses the player', (tester) async {
    useTvLayout();
    userDataSync.reset();
    addTearDown(userDataSync.reset);
    channelCount = 1;
    stubFavoriteChannel(0);
    final api = _MockUserLibrary();
    when(() => client.userLibraryApi).thenReturn(api);
    when(() => api.unmarkFavorite('ch0')).thenAnswer((_) async {});
    await pumpGuide(tester, miniPlayerMode: true, initialFilter: (GuideFilter.favorites, null));
    await focusGuideNode(tester, 'GuideChannel:0');
    await _holdSelect(tester);
    verify(() => api.unmarkFavorite('ch0')).called(1);
    expect(find.byType(EpgChannelCell), findsNothing);
    expect(_focusedLabel(), 'GuideMiniPlayer');
  });

  testWidgets('Watch explains why a station that left Favorites cannot be selected', (tester) async {
    useTvLayout();
    userDataSync.reset();
    addTearDown(userDataSync.reset);
    stubFavoriteChannel(0);
    final selections = <String>[];
    await pumpGuide(tester,
      miniPlayerMode: true, embedded: false,
      initialFilter: (GuideFilter.favorites, null),
      onChannelSelected: (id, _) => selections.add(id),
    );
    await focusGuideNode(tester, 'GuideProgramRow0:0');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.enter);
    final watch = find.descendant(of: _alertDialog, matching: find.textContaining('Watch'));
    expect(watch, findsOneWidget);
    final vm = guideModel(tester);
    userDataSync.publish(channelFavoriteKey(vm.channelForId('ch0')!.rawData)!, {'IsFavorite': false});
    await _pumpFrames(tester);
    expect(vm.surfingChannels, isEmpty);
    await tapAndPump(tester, watch);
    expect(selections, isEmpty);
    expect(find.text('Failed to play Channel 0'), findsOneWidget);
    expect(find.byType(LiveTvGuideScreen), findsOneWidget);
  });

  /// Focuses a row-0 cell two hours into the window and then steps right once,
  /// which is the only move permitted to rewrite the anchor. Returns the
  /// anchor's offset in minutes from the window start.
  Future<int> establishAnchor(WidgetTester tester) async {
    final seedIndex = _cellIndexForRow(0, 120);
    _nodeLabelled(tester, 'GuideProgramRow0:$seedIndex').requestFocus();
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();

    final focused = _focusedCell();
    expect(focused, isNotNull);
    expect(focused!.row, 0);
    expect(focused.index, seedIndex + 1);
    return _minutesIntoRowCell(0, focused.index);
  }

  Future<void> pressDown(WidgetTester tester, int times) async {
    for (var i = 0; i < times; i++) {
      await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowDown);
    }
  }

  testWidgets('browsing down the guide and back up keeps the same time in view', (tester) async {
    useTvLayout();
    await pumpGuide(tester);
    final anchor = await establishAnchor(tester);
    final offset = _horizontalOffsets(tester);
    expect(offset, isNotEmpty);
    Future<void> move(LogicalKeyboardKey key, int row) async {
      await _sendKeyAndPump(tester, key);
      expect(_horizontalOffsets(tester), offset, reason: 'horizontal scroll changed on row $row');
      expect(_focusedCell(), (row: row, index: _cellIndexForRow(row, anchor)));
    }

    // Includes clipped and oversized programs and the long scroll that used to drift.
    for (var row = 1; row <= 45; row++) {
      await move(LogicalKeyboardKey.arrowDown, row);
    }
    for (var row = 44; row >= 25; row--) {
      await move(LogicalKeyboardKey.arrowUp, row);
    }
  });

  /// Pumps a lineup one batch longer than the loader fetches, walks focus to
  /// the last loaded row (49), and leaves row 50's request outstanding.
  /// Returns the anchor's offset in minutes from the window start.
  Future<int> reachLoadedEdge(WidgetTester tester) async {
    useTvLayout();
    channelCount = _deferredChannelCount;
    deferredChannelId = _firstDeferredChannelId;

    await pumpGuide(tester);
    final anchorMinutes = await establishAnchor(tester);
    await pressDown(tester, 49);

    final focused = _focusedCell();
    expect(focused, isNotNull);
    expect(focused!.row, 49, reason: 'did not reach the last loaded row');
    expect(
      releaseDeferredGuide,
      isNotEmpty,
      reason: 'the next batch was never requested, so no row is loading',
    );
    return anchorMinutes;
  }

  Future<void> releaseGuideData(WidgetTester tester) async {
    for (final release in releaseDeferredGuide) {
      release();
    }
    releaseDeferredGuide.clear();
    await _pumpFrames(tester);
  }

  for (final moveToSearch in [false, true]) {
    final destination = moveToSearch ? 'channel search' : 'the program grid';
    testWidgets('a delayed guide page keeps focus in $destination', (tester) async {
      useTvLayout();
      channelCount = 3;
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvCategoryDisplay,
        LiveTvCategoryDisplay.groups,
      );
      stubGroups(const ChannelGroupLineup({'ch0': {'Sports'}}));
      await pumpGuide(tester);
      final vm = guideModel(tester);
      final start = vm.windowStart;
      final target = start.add(const Duration(minutes: 30));
      final lastCell = _cellIndexForRow(0, vm.guideWindow.inMinutes - 1);
      await focusGuideNode(tester, 'GuideProgramRow0:$lastCell');

      deferredChannelId = 'ch0';
      await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
      expect(releaseDeferredGuide, isNotEmpty);
      expect(vm.pendingWindowStart, target);
      expect(vm.windowStart, start);

      if (moveToSearch) {
        await expectFocusAfter(tester, LogicalKeyboardKey.arrowUp, 'GuideWindowBar:0');
        await expectFocusAfter(tester, LogicalKeyboardKey.arrowUp, 'GuideBrowse');
        await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
        if (_focusedLabel() == 'GuideShortcut:category:favorites') {
          await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
        }
        expect(_focusedLabel(), 'GuideSearch');
        expect(vm.pendingWindowStart, target);
      }

      deferredChannelId = null;
      await releaseGuideData(tester);
      expect(vm.windowStart, target);
      expect(vm.pendingWindowStart, isNull);
      if (moveToSearch) {
        expect(_focusedLabel(), 'GuideSearch');
      } else {
        expect(_focusedCell()?.row, 0);
      }
    });
  }

  testWidgets('a delayed guide page keeps a queued Down move', (tester) async {
    await reachLoadedEdge(tester);
    final vm = guideModel(tester);
    final target = vm.windowStart.add(const Duration(minutes: 30));
    final lastCell = _cellIndexForRow(49, vm.guideWindow.inMinutes - 1);
    await focusGuideNode(tester, 'GuideProgramRow49:$lastCell');

    final oldBatches = releaseDeferredGuide.length;
    deferredChannelId = 'ch0';
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
    expect(releaseDeferredGuide, hasLength(oldBatches + 1));
    expect(vm.pendingWindowStart, target);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowDown);
    expect(_focusedCell()?.row, 49);
    expect(vm.pendingWindowStart, target);

    deferredChannelId = null;
    releaseDeferredGuide.removeLast()();
    await _pumpFrames(tester);
    expect(vm.windowStart, target);
    expect(_focusedCell()?.row, 50);
    await releaseGuideData(tester);
    expect(_focusedCell()?.row, 50);
  });

  testWidgets('paging keeps the program selected while the new listings were pending', (tester) async {
    useTvLayout();
    channelCount = 3;
    await pumpGuide(tester);
    final vm = guideModel(tester);
    final start = vm.windowStart;
    final target = start.add(const Duration(minutes: 30));
    final lastCell = _cellIndexForRow(0, vm.guideWindow.inMinutes - 1);
    await focusGuideNode(tester, 'GuideProgramRow0:$lastCell');
    String? focusedTitle() => tester.widget<EpgProgramCell>(find.byWidgetPredicate(
      (widget) => widget is EpgProgramCell && widget.focused,
    )).title;
    final originalTitle = focusedTitle();
    deferredChannelId = 'ch0';
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
    expect(vm.pendingWindowStart, target);

    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
    final selectedTitle = focusedTitle();
    expect(selectedTitle, isNot(originalTitle));
    expect(vm.pendingWindowStart, target);
    deferredChannelId = null;
    await releaseGuideData(tester);

    expect(vm.windowStart, target);
    expect(focusedTitle(), selectedTitle);
  });

  testWidgets('paging focuses the correct program after a refresh splits its row', (tester) async {
    useTvLayout();
    channelCount = 1;
    await pumpGuide(tester);
    final vm = guideModel(tester);
    final start = vm.windowStart;
    final target = start.add(const Duration(minutes: 30));
    final anchor = vm.windowEnd;
    final lastCell = _cellIndexForRow(0, vm.guideWindow.inMinutes - 1);
    await focusGuideNode(tester, 'GuideProgramRow0:$lastCell');

    final programs = _programsFor('ch0');
    final first = programs[1];
    final split = target.add(const Duration(minutes: 5)).toIso8601String();
    final targetTitle = programs.lastWhere((program) =>
        !DateTime.parse(program['StartDate'] as String).isAfter(anchor))['Name'];
    final page = Completer<Map<String, dynamic>>();
    var refresh = false;
    when(() => _guideRequest(liveTvApi)).thenAnswer((_) async {
      if (!refresh) return page.future;
      return {'Items': [
        programs.first,
        {...first, 'EndDate': split},
        {...first, 'Id': 'inserted', 'Name': 'Inserted program', 'StartDate': split},
        ...programs.skip(2),
      ]};
    });
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
    expect(vm.pendingWindowStart, target);
    page.complete({'Items': programs});
    await tester.idle();
    expect(vm.windowStart, target);
    final visibleCount = vm.programsForChannel('ch0').length;
    refresh = true;
    await vm.recordingChanged();
    expect(vm.programsForChannel('ch0').length, visibleCount + 1);
    await _pumpFrames(tester);

    final focused = tester.widget<EpgProgramCell>(find.byWidgetPredicate(
      (widget) => widget is EpgProgramCell && widget.focused,
    ));
    expect(focused.title, targetTitle);
  });

  testWidgets('scrolling a Hebrew channel group keeps the program title visible', (tester) async {
    useLayout(InterfaceLayout.phone);
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.groups);
    await prefs.set(UserPreferences.epgMobileView, EpgMobileView.grid);
    stubGroups(const ChannelGroupLineup({'ch4': {'Sports'}}));
    when(() => _guideRequest(liveTvApi)).thenAnswer((_) async {
      final listings = _programsFor('ch4');
      listings.first['StartDate'] =
          _fixtureWindowStart.subtract(const Duration(minutes: 15)).toIso8601String();
      return {'Items': listings};
    });
    await pumpGuide(tester, surface: const Size(1800, 800), locale: const Locale('he'),
        initialFilter: (GuideFilter.all, 'Sports'));
    tester.view.physicalSize = phone;
    await _pumpFrames(tester);
    final title = find.descendant(of: find.byType(EpgProgramCell), matching: find.text('ch4 show 0'));
    expect(find.byIcon(Icons.keyboard_double_arrow_right_rounded), findsOneWidget);
    expect(find.byIcon(Icons.keyboard_double_arrow_left_rounded), findsNothing);
    final scroll = Scrollable.of(tester.element(title), axis: Axis.horizontal);
    expect(scroll.position.maxScrollExtent, greaterThan(95));
    scroll.position.jumpTo(95);
    await _pumpFrames(tester);
    expect(title.hitTestable(), findsOneWidget);
  });

  testWidgets('Left reaches channel search through the Hebrew TV filter rail', (tester) async {
    useTvLayout();
    await pumpGuide(tester, surface: const Size(1280, 720), locale: const Locale('he'));
    final rail = tester.widget<EpgFilterRail>(find.byType(EpgFilterRail));
    await focusGuideNode(tester, 'GuideFilter:0');
    for (var i = 1; i < rail.labels.length; i++) {
      await expectFocusAfter(tester, LogicalKeyboardKey.arrowLeft, rail.focusNodeFor(i).debugLabel!);
    }
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowLeft, 'GuideSearch');
  });

  testWidgets('TV arrows follow the visible Hebrew Browse header', (tester) async {
    useTvLayout();
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.groups);
    stubGroups(const ChannelGroupLineup({'ch0': {'Sports'}}));
    await pumpGuide(tester, surface: const Size(1280, 720), locale: const Locale('he'));
    await focusGuideNode(tester, 'GuideBrowse');
    const favorite = 'GuideShortcut:category:favorites';
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowLeft, favorite);
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowLeft, 'GuideSearch');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowRight, favorite);
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowRight, 'GuideBrowse');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
    expect(picker, findsOneWidget);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
    expect(picker, findsNothing);
    for (final target in ['GuideChannel:0', 'GuideWindowBar:0']) {
      await focusGuideNode(tester, target);
      await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
      expect(picker, findsOneWidget, reason: target);
      await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
      expect(picker, findsNothing);
      await focusGuideNode(tester, target);
      await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
      if (target == 'GuideChannel:0') {
        expect(_focusedCell()?.row, 0);
      } else {
        expect(_focusedLabel(), 'GuideWindowBar:1');
      }
    }
    await focusGuideNode(tester, 'GuideProgramRow0:0');
    final first = _nodeLabelled(tester, 'GuideProgramRow0:0').rect;
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowLeft, 'GuideProgramRow0:1');
    expect(_nodeLabelled(tester, 'GuideProgramRow0:1').rect.center.dx, lessThan(first.center.dx));
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowRight, 'GuideProgramRow0:0');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowRight, 'GuideChannel:0');
  });

  for (final action in ['wait', 'move up', 'open details', 'focus search']) {
    testWidgets('a loading row respects the viewer’s next action: $action', (tester) async {
      final anchor = await reachLoadedEdge(tester);
      void expectRow(int row) =>
          expect(_focusedCell(), (row: row, index: _cellIndexForRow(row, anchor)));
      await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowDown);
      expectRow(49);
      switch (action) {
        case 'move up':
          await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowUp);
          expectRow(48);
        case 'open details':
          await _sendKeyAndPump(tester, LogicalKeyboardKey.enter);
          expect(_alertDialog, findsOneWidget);
        case 'focus search':
          await focusGuideNode(tester, 'GuideSearch');
          expect(_focusedLabel(), 'GuideSearch');
      }
      await releaseGuideData(tester);
      if (action == 'open details') {
        expect(_focusedCell(), isNull);
        Navigator.of(tester.element(_alertDialog)).pop();
        await _pumpFrames(tester);
        expectRow(49);
      } else if (action == 'focus search') {
        expect(_focusedLabel(), 'GuideSearch');
      } else {
        expectRow(action == 'wait' ? 50 : 48);
      }
    });
  }

  testWidgets('browse from listings through the header, channel column and page controls', (tester) async {
    useTvLayout();
    await pumpGuide(tester);
    Future<void> move(LogicalKeyboardKey key, String label) => expectFocusAfter(tester, key, label);
    await focusGuideNode(tester, 'GuideProgramRow0:0');
    await move(LogicalKeyboardKey.arrowUp, 'GuideWindowBar:0');
    await move(LogicalKeyboardKey.arrowUp, 'GuideFilter:0');
    await move(LogicalKeyboardKey.arrowDown, 'GuideWindowBar:0');
    for (final index in [1, 2, 3, 4, 5, 5]) {
      await move(LogicalKeyboardKey.arrowRight, 'GuideWindowBar:$index');
    }
    for (var index = 4; index >= 0; index--) {
      await move(LogicalKeyboardKey.arrowLeft, 'GuideWindowBar:$index');
    }
    await move(LogicalKeyboardKey.arrowDown, 'GuideChannel:0');
    await move(LogicalKeyboardKey.arrowDown, 'GuideChannel:1');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowRight);
    expect(_focusedLabel(), startsWith('GuideProgramRow1:'));
    await move(LogicalKeyboardKey.arrowLeft, 'GuideChannel:1');
    await move(LogicalKeyboardKey.arrowUp, 'GuideChannel:0');
    await move(LogicalKeyboardKey.arrowLeft, 'GuideFilter:0');
    await focusGuideNode(tester, 'GuideChannel:0');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.mediaFastForward);
    expect(_focusedLabel(), startsWith('GuideChannel:'));
    final pagedRow = int.parse(_focusedLabel()!.split(':').last);
    expect(pagedRow, greaterThan(0));
    await move(LogicalKeyboardKey.mediaRewind, 'GuideChannel:0');

    final anchorMinutes = await establishAnchor(tester);
    final offsets = _horizontalOffsets(tester);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.mediaFastForward);
    expect(_focusedCell()!.row, pagedRow);
    expect(_focusedCell()!.index, _cellIndexForRow(pagedRow, anchorMinutes));
    expect(_horizontalOffsets(tester), offsets);

    await _sendKeyAndPump(tester, LogicalKeyboardKey.mediaRewind);
    expect(_focusedCell()!.row, 0);
    expect(_focusedCell()!.index, _cellIndexForRow(0, anchorMinutes));
    expect(_horizontalOffsets(tester), offsets);
  });

  testWidgets(
    'a paged-ahead guide does not re-anchor at a half-hour boundary',
    (tester) async {
      var now = DateTime(2026, 9, 11, 10, 20);
      await pumpGuide(tester, now: () => now);
      final liveRange = _windowRangeText(tester);

      final next = _nodeLabelled(tester, 'GuideWindowBar:2');
      next.requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      final futureRange = _windowRangeText(tester);
      expect(futureRange, isNot(liveRange));
      expect(_focusedLabel(), 'GuideWindowBar:2');

      // Advance the Guide clock and the test timer past the half-hour boundary.
      now = now.add(const Duration(minutes: 11));
      await tester.pump(const Duration(minutes: 11));

      expect(_windowRangeText(tester), futureRange);
      expect(_focusedLabel(), 'GuideWindowBar:2');
    },
  );

  testWidgets('compact desktop search keeps its height when Clear appears', (tester) async {
    useLayout(InterfaceLayout.desktop);
    await pumpGuide(tester, surface: const Size(900, 430));
    final field = find.byType(TextField);
    expect(tester.getSize(field).height, 38);
    expect(tester.getSize(find.byType(EpgHeroPreview)).height, EpgHeroPreview.compactHeight);
    await tester.enterText(field, 'ch1');
    await _pumpFrames(tester);
    expect(tester.getSize(field).height, 38);
    final clear = find.descendant(of: field, matching: find.byType(IconButton));
    expect(tester.getSize(clear), const Size.square(38));
    await tester.tap(clear);
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
  });

  testWidgets('landscape width is restored after a stale portrait resume', (tester) async {
    useLayout(InterfaceLayout.phone);
    const wide = Size(1500, 700);
    final now = DateTime(2026, 9, 11, 10, 10);
    await pumpGuide(tester, surface: wide, now: () => now);
    final vm = guideModel(tester);
    final landscapeWindow = vm.guideWindow;
    tester.view.physicalSize = phone;
    await _pumpFrames(tester);
    await vm.setWindowStart(vm.windowStart.subtract(const Duration(days: 1)));
    expect(vm.atLivePosition, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _pumpFrames(tester);
    expect(vm.guideWindow, lessThan(landscapeWindow));
    expect(vm.atLivePosition, isTrue);
    expect(vm.windowStart, guideLeftEdge(now));
    tester.view.physicalSize = wide;
    await _pumpFrames(tester);
    expect(vm.guideWindow, landscapeWindow);
  });

  double keyboardTop(WidgetTester tester) =>
      (tester.view.physicalSize.height - tester.view.viewInsets.bottom) / tester.view.devicePixelRatio;

  testWidgets('landscape search keeps its field and matches above a tall keyboard', (tester) async {
    useLayout(InterfaceLayout.phone);
    userDataSync.reset();
    addTearDown(userDataSync.reset);
    channelCount = 5;
    final api = _MockUserLibrary();
    when(() => client.userLibraryApi).thenReturn(api);
    when(() => api.markFavorite('ch4')).thenAnswer((_) async {});
    when(() => api.unmarkFavorite('ch4')).thenAnswer((_) async {});
    await pumpGuide(tester, surface: const Size(640, 360));
    final field = find.byType(TextField);
    await tester.tap(field);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await _pumpFrames(tester);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    tester.testTextInput.enterText('Channel 4');
    await _pumpFrames(tester);
    final match = find.widgetWithText(ListTile, 'Channel 4').hitTestable();
    final heart = find.descendant(of: match, matching: find.byIcon(Icons.favorite));
    expect(match, findsOneWidget);
    expect(tester.getCenter(match).dy, lessThan(keyboardTop(tester)));
    expect(heart, findsNothing);
    await tester.longPress(match);
    await _pumpFrames(tester);
    expect(heart, findsOneWidget);
    await tester.longPress(match);
    await _pumpFrames(tester);
    expect(heart, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a tall portrait keyboard leaves the channel results clickable', (tester) async {
    useLayout(InterfaceLayout.phone);
    await pumpRoutedGuide(tester, const Size(360, 600), guideWithPlayerRoute());
    final field = find.byType(TextField);
    await tester.tap(field);
    tester.view.viewInsets = const FakeViewPadding(bottom: 500);
    await _pumpFrames(tester);
    tester.testTextInput.enterText('Channel 4');
    await _pumpFrames(tester);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    final station = find.widgetWithText(ListTile, 'Channel 4').hitTestable();
    expect(station, findsOneWidget);
    expect(tester.getCenter(station).dy, lessThan(keyboardTop(tester)));
    await tapAndPump(tester, station);
    expect(find.text('Playing ch4'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('portrait group search fits a tappable result above the keyboard', (tester) async {
    useLayout(InterfaceLayout.phone);
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.groups);
    await prefs.set(UserPreferences.epgMobileView, EpgMobileView.grid);
    stubGroups(const ChannelGroupLineup({'ch4': {'Sports'}}));
    await pumpRoutedGuide(
      tester,
      const Size(360, 780),
      guideWithPlayerRoute(initialFilter: (GuideFilter.all, 'Sports')),
    );
    final vm = guideModel(tester);
    expect(vm.selectedGroup, 'Sports');
    final field = find.byType(TextField);
    await tester.tap(field);
    tester.view.viewInsets = const FakeViewPadding(bottom: 620);
    await _pumpFrames(tester);
    tester.testTextInput.enterText('Channel');
    await _pumpFrames(tester);
    expect(vm.filteredChannels.map((channel) => channel.id), ['ch4']);
    final station = find.widgetWithText(ListTile, 'Channel 4').hitTestable();
    expect(station, findsOneWidget);
    expect(tester.getCenter(station).dy, lessThan(keyboardTop(tester)));
    await tapAndPump(tester, station);
    expect(find.text('Playing ch4'), findsOneWidget);
  });

  testWidgets('narrow landscape search leaves room to read and edit its query', (tester) async {
    useLayout(InterfaceLayout.phone);
    await pumpRoutedGuide(tester, const Size(640, 360), guideWithPlayerRoute());
    final field = find.byType(TextField);
    await tester.tap(field);
    tester.view.physicalSize = const Size(320, 280);
    tester.view.viewInsets = const FakeViewPadding(bottom: 215);
    await _pumpFrames(tester);
    tester.testTextInput.enterText('Channel 4');
    await _pumpFrames(tester);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(tester.getSize(find.byType(EditableText)).width, greaterThanOrEqualTo(48));
    final station = find.widgetWithText(ListTile, 'Channel 4').hitTestable();
    expect(station, findsOneWidget);
    expect(tester.getCenter(station).dy, lessThan(keyboardTop(tester)));
    await tapAndPump(tester, station);
    expect(find.text('Playing ch4'), findsOneWidget);
  });

  testWidgets('compact landscape search explains denied listings and keeps stations accessible', (tester) async {
    useLayout(InterfaceLayout.phone);
    final request = RequestOptions();
    when(() => _guideRequest(liveTvApi)).thenThrow(DioException(
      requestOptions: request, response: Response(requestOptions: request, statusCode: 403),
    ));
    await pumpGuide(tester, surface: const Size(640, 360));
    await tester.tap(find.byType(TextField));
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await _pumpFrames(tester);
    expect(find.textContaining('Failed to load guide').hitTestable(), findsOneWidget);
    final station = find.widgetWithText(ListTile, 'Channel 0');
    await tester.ensureVisible(station);
    await _pumpFrames(tester);
    expect(station.hitTestable(), findsOneWidget);
    expect(tester.getCenter(station.hitTestable()).dy, lessThan(keyboardTop(tester)));
  });

  testWidgets('a long listings denial leaves stations tappable above the keyboard', (tester) async {
    useLayout(InterfaceLayout.phone);
    const reason = 'Programme listings are restricted for this viewer. Contact your server administrator '
        'to check that your Live TV permissions and your subscription for this programme guide are still active.';
    final request = RequestOptions();
    when(() => _guideRequest(liveTvApi)).thenThrow(DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 403, data: {'message': reason}),
    ));
    await pumpRoutedGuide(tester, const Size(640, 500), guideWithPlayerRoute());
    final station = find.byWidgetPredicate((widget) => switch (widget) {
      EpgChannelCell(name: 'Channel 0') || ListTile(title: Text(data: 'Channel 0')) => true,
      _ => false,
    });
    expect(guideModel(tester).filteredChannels.map((channel) => channel.id), contains('ch0'));
    await tester.tap(find.byType(TextField));
    tester.view.physicalSize = const Size(360, 280);
    tester.view.viewInsets = const FakeViewPadding(bottom: 132);
    await _pumpFrames(tester);
    expect(find.textContaining(reason), findsOneWidget);
    final rows = find.byWidgetPredicate(
      (widget) => widget is Scrollable && widget.axisDirection == AxisDirection.down,
    );
    expect(tester.getSize(rows.first).height, greaterThan(0));
    await tester.scrollUntilVisible(station, 48, scrollable: rows.first, maxScrolls: 8);
    await _pumpFrames(tester);
    expect(station.hitTestable(), findsOneWidget);
    expect(tester.getCenter(station.hitTestable()).dy, lessThan(keyboardTop(tester)));
    await tapAndPump(tester, station.hitTestable());
    expect(find.text('Playing ch0'), findsOneWidget);
  });

  testWidgets('a long listings denial still leaves a phone station tappable with the keyboard closed', (tester) async {
    useLayout(InterfaceLayout.phone);
    const reason = 'Programme listings are restricted for this viewer. Contact your server administrator '
        'to check that your Live TV permissions and your subscription for this programme guide are still active.';
    final request = RequestOptions();
    when(() => _guideRequest(liveTvApi)).thenThrow(DioException(
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 403, data: {'message': reason}),
    ));
    await pumpRoutedGuide(tester, const Size(640, 360), guideWithPlayerRoute());
    expect(find.textContaining(reason), findsOneWidget);
    final station = find.byWidgetPredicate((widget) => widget is EpgChannelCell && widget.name == 'Channel 0');
    expect(station.hitTestable(), findsOneWidget);
    await tapAndPump(tester, station);
    expect(find.text('Playing ch0'), findsOneWidget);
  });

  testWidgets('Up from category Retry returns to search above a tall keyboard', (tester) async {
    useLayout(InterfaceLayout.phone);
    channelCount = 2;
    stubGroups(const ChannelGroupLineup({}, programmeCategories: {'sports'}));
    when(() => _guideRequest(liveTvApi)).thenAnswer((inv) async {
      final ids = inv.namedArguments[#channelIds] as List;
      return {
        'Items': [for (final id in ids.where((id) => id != 'ch0')) ..._programsFor(id, sports: true)],
        if (inv.namedArguments[#isSports] == true) 'FailedChannelIds': ['ch0'],
      };
    });
    await pumpGuide(tester, surface: const Size(640, 360));
    guideModel(tester).setFilter(GuideFilter.sports);
    await _pumpFrames(tester);
    final field = find.byType(TextField);
    await tester.tap(field);
    tester.view.viewInsets = const FakeViewPadding(bottom: 212);
    await _pumpFrames(tester);
    expect(find.text('Channel 1').hitTestable(), findsOneWidget);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await _pumpFrames(tester);
    await focusGuideNode(tester, 'GuideCategoryRetry');
    expect(_focusedLabel(), 'GuideCategoryRetry');
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowUp);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
  });

  testWidgets('narrow landscape phone search leaves room for the query and Clear', (tester) async {
    useLayout(InterfaceLayout.phone);
    tester.view.viewInsets = const FakeViewPadding(bottom: 75);
    await pumpGuide(tester, surface: const Size(300, 280));
    final field = find.byType(TextField);
    expect(tester.getSize(field).height, greaterThanOrEqualTo(kMinInteractiveDimension));
    await tester.enterText(field, 'ch1');
    await _pumpFrames(tester);
    expect(tester.getSize(find.byType(EditableText)).width, greaterThanOrEqualTo(kMinInteractiveDimension));
    final clear = find.descendant(of: field, matching: find.byType(IconButton));
    final size = tester.getSize(clear);
    expect(size.shortestSide, greaterThanOrEqualTo(kMinInteractiveDimension));
    await tester.tap(clear);
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
  });

  testWidgets('narrow portrait Browse keeps space to enter a query', (tester) async {
    useLayout(InterfaceLayout.phone);
    const group = 'US | Regional Sports and Local Stations';
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.groups,
    );
    stubGroups(const ChannelGroupLineup({'ch1': {group}}));
    await pumpGuide(tester, surface: const Size(280, 720), initialFilter: (GuideFilter.all, group));
    final field = find.byType(TextField);
    final browse = find.descendant(of: find.byTooltip('Filters'), matching: find.byType(FilledButton));
    expect(browse.hitTestable(), findsOneWidget);
    await tester.enterText(field, 'Station');
    await _pumpFrames(tester);
    expect(tester.getSize(find.byType(EditableText)).width, greaterThanOrEqualTo(kMinInteractiveDimension));
  });

  testWidgets('landscape phones can tap the full-height Browse button', (tester) async {
    useLayout(InterfaceLayout.phone);
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.groups);
    stubGroups(const ChannelGroupLineup({'ch1': {'Local'}}));
    await pumpGuide(tester, surface: const Size(900, 430));
    final browse = find.descendant(of: find.byTooltip('Filters'), matching: find.byType(FilledButton));
    expect(tester.getSize(browse).shortestSide, greaterThanOrEqualTo(kMinInteractiveDimension));
    await tapAndPump(tester, browse);
    expect(picker, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the full Guide loads artwork and the mini Guide skips it on both focus targets', (tester) async {
    useTvLayout();
    channelCount = 1;
    final images = _MockImageApi();
    when(() => client.imageApi).thenReturn(images);
    when(() => images.getPrimaryImageUrl(any(), maxHeight: any(named: 'maxHeight'),
        maxWidth: any(named: 'maxWidth'), tag: 'show-art')).thenAnswer(
      (call) => 'https://example.test/${call.positionalArguments.single}.png',
    );
    when(() => liveTvApi.getProgram(any(), userId: 'user')).thenAnswer((call) async => {
      ..._programsFor('ch0').firstWhere((p) => p['Id'] == call.positionalArguments.single),
      'ImageTags': {'Primary': 'show-art'},
    });
    await pumpGuide(tester);
    await focusGuideNode(tester, 'GuideProgramRow0:0');
    await tester.pump(const Duration(seconds: 1));
    final image = find.descendant(of: find.byType(EpgHeroPreview), matching: find.byType(CachedNetworkImage));
    expect(tester.widget<CachedNetworkImage>(image).imageUrl, 'https://example.test/ch0-p0.png');
    verify(() => liveTvApi.getProgram(any(), userId: any(named: 'userId'))).called(greaterThan(0));
    await tester.pumpWidget(const SizedBox());
    clearInteractions(liveTvApi);
    await pumpGuide(tester, miniPlayerMode: true);
    await focusGuideNode(tester, 'GuideProgramRow0:0');
    expect(_focusedLabel(), 'GuideProgramRow0:0');
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(EpgHeroPreview), findsNothing);
    verifyNever(() => liveTvApi.getProgram(any(), userId: any(named: 'userId')));
    await focusGuideNode(tester, 'GuideChannel:0');
    expect(_focusedLabel(), 'GuideChannel:0');
    await tester.pump(const Duration(seconds: 1));
    verifyNever(() => liveTvApi.getProgram(any(), userId: any(named: 'userId')));
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowUp, 'GuideMiniPlayer');
    await tester.pump(const Duration(seconds: 1));
    verifyNever(() => liveTvApi.getProgram(any(), userId: any(named: 'userId')));
  });

  Future<void> back(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  }

  testWidgets('Back retries the live window after a newer date request fails', (tester) async {
    useTvLayout();
    channelCount = 8;
    await openGuideRoute(tester);
    final vm = guideModel(tester);
    final tomorrow = vm.windowStart.add(const Duration(days: 1));
    expect(await vm.setWindowStart(tomorrow), isTrue);
    await focusGuideNode(tester, 'GuideChannel:0');

    deferredChannelId = 'ch0';
    await tester.binding.handlePopRoute();
    await _pumpFrames(tester);
    expect(releaseDeferredGuide, hasLength(1));
    final failures = vm.failedWindowMoveRevision;
    guideFailure = TimeoutException('offline');
    expect(await vm.setDate(tomorrow.add(const Duration(days: 1))), isFalse);
    expect(vm.failedWindowMoveRevision, failures + 1);
    deferredChannelId = null;
    guideFailure = null;
    releaseDeferredGuide.single();
    await _pumpFrames(tester);

    expect(vm.windowStart, tomorrow);
    await back(tester);
    expect(find.byType(LiveTvGuideScreen), findsOneWidget);
    expect(vm.atLivePosition, isTrue);
  });

  for (final recovery in ['resume', 'Retry', 'none']) {
    testWidgets('Back after a failed live reset follows the recovery result ($recovery)', (tester) async {
      useTvLayout();
      channelCount = 8;
      await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvLastChannelId, 'ch3');
      await openGuideRoute(tester);
      final vm = guideModel(tester);
      final liveStart = vm.windowStart;
      expect(await vm.setDate(DateUtils.addDaysToDate(vm.guideDate, -1)), isTrue);
      await focusGuideNode(tester, 'GuideChannel:4');
      final failures = vm.failedWindowMoveRevision;
      clearInteractions(liveTvApi);
      guideFailure = TimeoutException('offline');
      await tester.binding.handlePopRoute();
      await _pumpFrames(tester);
      verify(() => _guideRequest(liveTvApi, start: liveStart)).called(1);
      expect(vm.failedWindowMoveRevision, failures + 1);
      expect(vm.atLivePosition, isFalse);

      final resumes = recovery == 'resume';
      if (resumes) {
        guideFailure = null;
      } else {
        when(() => _channelsRequest(liveTvApi)).thenThrow(StateError('offline'));
      }
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pumpFrames(tester);
      expect(vm.state, resumes ? GuideState.ready : GuideState.error);
      if (recovery == 'Retry') {
        guideFailure = null;
        when(() => _channelsRequest(liveTvApi)).thenAnswer((_) async => {
          'Items': [for (var i = 0; i < channelCount; i++) _channelRaw(i)],
        });
        await tapAndPump(tester, find.text('Retry'));
        expect(vm.state, GuideState.ready);
        expect(vm.windowStart, liveStart);
      }
      final recovers = recovery != 'none';
      if (recovers) {
        expect(vm.atLivePosition, isTrue);
        await focusGuideNode(tester, 'GuideChannel:4');
      }
      await back(tester);
      expect(find.byType(LiveTvGuideScreen), recovers ? findsOneWidget : findsNothing);
      if (recovers) expect(_focusedLabel(), 'GuideChannel:3');
    });
  }

  testWidgets('Back can close the phone Guide after an off-live lineup Retry fails', (tester) async {
    useLayout(InterfaceLayout.phone);
    channelCount = 8;
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvLastChannelId, 'ch3');
    await openGuideRoute(tester);
    final vm = guideModel(tester);
    final future = vm.windowStart.add(const Duration(hours: 2));
    expect(await vm.setWindowStart(future), isTrue);

    guideFailure = const FormatException('Malformed listings');
    await vm.recordingChanged();
    await _pumpFrames(tester);
    expect(vm.state, GuideState.error);
    when(() => _channelsRequest(liveTvApi)).thenThrow(StateError('Lineup unavailable'));
    clearInteractions(liveTvApi);
    await tapAndPump(tester, find.text('Retry'));
    verify(() => _channelsRequest(liveTvApi)).called(1);
    expect(vm.state, GuideState.error);
    expect(vm.windowStart, future);
    expect(vm.filteredChannels.map((channel) => channel.id), contains('ch3'));

    await back(tester);
    expect(find.byType(LiveTvGuideScreen), findsOneWidget);
    await back(tester);
    expect(find.byType(LiveTvGuideScreen), findsNothing);
  });

  testWidgets('Back returns to live after the picker recovers from a failed live reset', (tester) async {
    useTvLayout();
    channelCount = 8;
    await openGuideRoute(tester);
    final vm = guideModel(tester);
    final liveStart = vm.windowStart;
    final day = DateUtils.addDaysToDate(vm.guideDate, -1);
    expect(await vm.setDate(day), isTrue);
    await focusGuideNode(tester, 'GuideChannel:0');
    final failures = vm.failedWindowMoveRevision;
    clearInteractions(liveTvApi);
    guideFailure = TimeoutException('offline');
    await tester.binding.handlePopRoute();
    await _pumpFrames(tester);
    verify(() => _guideRequest(liveTvApi, start: liveStart)).called(1);
    expect(vm.failedWindowMoveRevision, failures + 1);
    expect(vm.atLivePosition, isFalse);

    guideFailure = null;
    final target = DateUtils.addDaysToDate(day, day.day == 1 ? 1 : -1);
    await tapAndPump(tester, find.byIcon(Icons.calendar_today));
    final calendar = find.byType(CalendarDatePicker);
    await tapAndPump(tester, find.descendant(of: calendar, matching: find.text('${target.day}')));
    await tapAndPump(tester, find.text('OK'));
    expect(DateUtils.isSameDay(vm.guideDate, target), isTrue);
    await focusGuideNode(tester, 'GuideChannel:0');
    await tester.binding.handlePopRoute();
    await _pumpFrames(tester);
    expect(find.byType(LiveTvGuideScreen), findsOneWidget);
    expect(vm.atLivePosition, isTrue);
  });

  testWidgets('Back stays in the Guide after an automatic live reset recovers', (tester) async {
    useTvLayout();
    channelCount = 8;
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvLastChannelId, 'ch3');
    var now = DateTime(2026, 9, 11, 10, 20);
    await openGuideRoute(tester, now: () => now);
    final vm = guideModel(tester);
    await focusGuideNode(tester, 'GuideChannel:4');

    const elapsed = Duration(minutes: 11);
    now = now.add(elapsed);
    final liveStart = guideLeftEdge(now);
    final failures = vm.failedWindowMoveRevision;
    guideFailure = TimeoutException('offline');
    await back(tester);
    expect(vm.failedWindowMoveRevision, failures + 1);
    expect(vm.windowStart, isNot(liveStart));

    guideFailure = null;
    await tester.pump(elapsed);
    await _pumpFrames(tester);
    expect(vm.windowStart, liveStart);
    await focusGuideNode(tester, 'GuideChannel:4');
    await back(tester);
    expect(find.byType(LiveTvGuideScreen), findsOneWidget);
    expect(_focusedLabel(), 'GuideChannel:3');
  });

  testWidgets('Back at the live time restores focus after a failed resize', (tester) async {
    useTvLayout();
    channelCount = 8;
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvLastChannelId, 'ch3');
    await openGuideRoute(tester);
    final vm = guideModel(tester);
    final start = vm.windowStart;
    final width = vm.guideWindow;
    final failures = vm.failedWindowMoveRevision;
    guideFailure = TimeoutException('offline');
    tester.view.physicalSize = const Size(1700, 700);
    await _pumpFrames(tester);
    expect(vm.failedWindowMoveRevision, failures + 1);
    expect(vm.atLivePosition, isTrue);
    expect(vm.windowStart, start);
    expect(vm.guideWindow, width);

    await focusGuideNode(tester, 'GuideChannel:4');
    clearInteractions(liveTvApi);
    await back(tester);
    verifyZeroInteractions(liveTvApi);
    expect(_focusedLabel(), 'GuideChannel:3');
  });

  testWidgets('TV back returns to the tuned channel, then header, then exits', (
    tester,
  ) async {
    useTvLayout();
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvLastChannelId,
      'ch3',
    );
    await openGuideRoute(tester);
    _nodeLabelled(tester, 'GuideChannel:4').requestFocus();
    await tester.pumpAndSettle();
    clearInteractions(liveTvApi);
    await back(tester);
    expect(_focusedLabel(), 'GuideChannel:3');
    // Already live, so returning to the channel reloads nothing.
    verifyZeroInteractions(liveTvApi);
    await back(tester);
    expect(_focusedLabel(), 'GuideFilter:0');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideWindowBar:0');
    await expectFocusAfter(tester, LogicalKeyboardKey.arrowDown, 'GuideChannel:3');

    // Re-entering the rows starts the same sequence again.
    _nodeLabelled(tester, 'GuideChannel:4').requestFocus();
    await tester.pumpAndSettle();
    await back(tester);
    expect(_focusedLabel(), 'GuideChannel:3');
    await back(tester);
    expect(_focusedLabel(), 'GuideFilter:0');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(LiveTvGuideScreen), findsNothing);
  });

  for (final layout in [InterfaceLayout.desktop, InterfaceLayout.tv]) {
    testWidgets('filtering out the entry channel updates the hero and lets Back exit on ${layout.name}', (tester) async {
      useLayout(layout);
      stubFavoriteChannel(5);
      await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvLastChannelId, 'ch0');
      await openGuideRoute(tester);
      await focusGuideNode(tester, 'GuideChannel:0');
      String? hero() => tester.widget<EpgHeroPreview>(find.byType(EpgHeroPreview)).title;
      expect(hero(), 'Channel 0');
      final rail = tester.widget<EpgFilterRail>(find.byType(EpgFilterRail));
      rail.onSelect(rail.labels.indexOf('Favorites'));
      await tester.pumpAndSettle();
      expect(_focusedLabel(), 'GuideChannel:0');
      expect(hero(), 'Channel 5');
      await back(tester);
      if (layout == InterfaceLayout.tv) {
        expect(_focusedLabel(), startsWith('GuideFilter:'));
        await back(tester);
      }
      expect(find.byType(LiveTvGuideScreen), findsNothing);
    });
  }

  testWidgets('closing Browse keeps the focused station when another favorite appears above it', (tester) async {
    useTvLayout();
    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvCategoryDisplay, LiveTvCategoryDisplay.groups);
    userDataSync.reset();
    addTearDown(userDataSync.reset);
    stubFavoriteChannel(5);
    stubGroups(const ChannelGroupLineup({'ch1': {'Local'}}));
    await pumpGuide(tester, initialFilter: (GuideFilter.favorites, null));
    await focusGuideNode(tester, 'GuideChannel:0');
    final vm = guideModel(tester);
    userDataSync.publish(channelFavoriteKey(vm.channelForId('ch1')!.rawData)!, {'IsFavorite': true});
    expect(vm.filteredChannels.map((c) => c.id), ['ch1', 'ch5']);
    await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowLeft);
    expect(picker, findsOneWidget);
    Navigator.of(tester.element(picker)).pop();
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:1');
  });

  testWidgets('the TV preview follows the focused row when its station disappears during a rebind', (tester) async {
    useTvLayout();
    userDataSync.reset();
    addTearDown(userDataSync.reset);
    stubFavoriteChannel(5);
    await openGuideRoute(tester);
    final vm = guideModel(tester);
    void favorite(String id, bool value) {
      userDataSync.publish(channelFavoriteKey(vm.channelForId(id)!.rawData)!, {'IsFavorite': value});
    }
    favorite('ch8', true);
    vm.setFilter(GuideFilter.favorites);
    await _pumpFrames(tester);
    await focusGuideNode(tester, 'GuideChannel:0');
    String? preview() => tester.widget<EpgHeroPreview>(find.byType(EpgHeroPreview)).title;
    expect(preview(), 'Channel 5');

    favorite('ch1', true);
    expect(vm.filteredChannels.map((c) => c.id), ['ch1', 'ch5', 'ch8']);
    favorite('ch5', false);
    await _pumpFrames(tester);
    expect(vm.filteredChannels.map((c) => c.id), ['ch1', 'ch8']);
    expect(_focusedLabel(), 'GuideChannel:0');
    expect(preview(), 'Channel 1');
  });

  testWidgets('a lineup change behind the player leaves focus on the player', (tester) async {
    useTvLayout();
    stubFavoriteChannel(5);
    await openGuideRoute(tester);
    await establishAnchor(tester);
    final vm = guideModel(tester);
    final rail = tester.widget<EpgFilterRail>(find.byType(EpgFilterRail));
    final player = FocusNode(debugLabel: 'Player');
    addTearDown(player.dispose);
    Navigator.of(tester.element(find.byType(LiveTvGuideScreen))).push(
      MaterialPageRoute<void>(builder: (_) => Focus(focusNode: player, autofocus: true, child: const SizedBox())),
    );
    await tester.pumpAndSettle();
    expect(player.hasPrimaryFocus, isTrue);
    rail.onSelect(rail.labels.indexOf('Favorites'));
    await tester.pumpAndSettle();
    expect(vm.filteredChannels.map((c) => c.id), ['ch5']);
    expect(player.hasPrimaryFocus, isTrue);
  });

  testWidgets(
    'returning from the player focuses the preference channel, not the '
    'one launched',
    (tester) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const LiveTvGuideScreen()),
          GoRoute(
            path: Destinations.liveTvPlayer,
            builder: (_, _) => const Scaffold(body: SizedBox.shrink()),
          ),
        ],
      );
      addTearDown(router.dispose);

      await tester.pumpWidget(
        MaterialApp.router(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      );
      await tester.pumpAndSettle();

      // Launch ch0 from the guide.
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      // The player route is up. Simulate it having switched to ch3 while the
      // guide waited underneath, exactly as the carousel does.
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvLastChannelId,
        'ch3',
      );

      router.pop();
      await tester.pumpAndSettle();

      expect(_focusedLabel(), 'GuideChannel:3');
    },
  );

  for (final layout in [InterfaceLayout.desktop, InterfaceLayout.tv]) {
    for (final lastChannel in [null, 'ch2']) {
      testWidgets('Back from a past guide window restores the tuned channel on ${layout.name} ($lastChannel)', (tester) async {
        useLayout(layout);
        await openGuideRoute(tester);
        if (lastChannel != null) {
          await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvLastChannelId, lastChannel);
        } else {
          await focusGuideNode(tester, 'GuideChannel:3');
        }
        final vm = guideModel(tester);
        final live = vm.windowStart;
        await focusGuideNode(tester, 'GuideWindowBar:0');
        await _sendKeyAndPump(tester, LogicalKeyboardKey.enter);
        expect(vm.windowStart.isBefore(live), isTrue);
        if (layout == InterfaceLayout.tv) {
          // Back from the TV header exits. Return to the grid to re-home it.
          await _sendKeyAndPump(tester, LogicalKeyboardKey.arrowDown);
          expect(_focusedLabel(), startsWith('GuideChannel:'));
        }
        await back(tester);
        expect(find.byType(LiveTvGuideScreen), findsOneWidget);
        expect(vm.windowStart, live);
        expect(vm.atLivePosition, isTrue);
        expect(_focusedLabel(), lastChannel == null ? 'GuideChannel:0' : 'GuideChannel:2');
      });
    }
  }
}
