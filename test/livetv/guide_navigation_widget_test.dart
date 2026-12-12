import 'dart:async';

import 'package:custom_tv_text_field/custom_tv_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin_design/moonfin_design.dart';
import 'package:playback_core/playback_core.dart';
import 'package:moonfin/data/services/user_data_sync.dart';
import 'package:moonfin/data/viewmodels/live_tv_guide_view_model.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_channel_cell.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_filter_rail.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_now_next_card.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_program_cell.dart';
import 'package:moonfin/ui/screens/livetv/guide/guide_filter_picker.dart';
import 'package:moonfin/ui/widgets/live_tv/live_tv_mini_player.dart';
import 'package:moonfin/ui/widgets/local_search_field.dart';
import 'package:moonfin/ui/widgets/overlay_sheet.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_hero_preview.dart';
import 'package:moonfin/ui/screens/livetv/guide/guide_window.dart';
import 'package:moonfin/ui/screens/livetv/live_tv_guide_screen.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/interface_layout.dart';

class _MockMediaServerClient extends Mock implements MediaServerClient {}

class _MockLiveTvApi extends Mock implements LiveTvApi, ChannelGroupApi {}

class _MockPlaybackManager extends Mock implements PlaybackManager {}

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
late DateTime _fixtureNow;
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

List<Map<String, dynamic>> _programsFor(String channelId) {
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _MockMediaServerClient client;
  late _MockLiveTvApi liveTvApi;

  /// Overridable per test so a lineup can outgrow a single program batch.
  late int channelCount;

  /// When set, any guide request covering this channel is held open until the
  /// test releases it, so its row can be observed mid-load.
  String? deferredChannelId;
  late List<VoidCallback> releaseDeferredGuide;

  setUp(() async {
    await GetIt.instance.reset();
    SharedPreferences.setMockInitialValues(const {});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<PreferenceStore>(store);
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));

    channelCount = _channelCount;
    _fixtureNow = DateTime(2026, 1, 10, 10, 15);
    _fixtureWindowStart = guideLeftEdge(_fixtureNow);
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
    when(() => client.userId).thenReturn('user');
    when(() => liveTvApi.getChannelGroups(userId: 'user'))
        .thenAnswer((_) async => ChannelGroupLineup.unavailable);

    when(
      () => liveTvApi.getChannels(
        startIndex: any(named: 'startIndex'),
        limit: any(named: 'limit'),
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
      ),
    ).thenAnswer(
      (_) async => <String, dynamic>{
        'Items': [for (var i = 0; i < channelCount; i++) _channelRaw(i)],
      },
    );

    when(
      () => liveTvApi.getGuide(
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
      final ids =
          (invocation.namedArguments[#channelIds] as List?)?.cast<String>() ??
          const <String>[];
      final payload = <String, dynamic>{
        'Items': [for (final id in ids) ..._programsFor(id)],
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
    DateTime Function()? now,
    GuideFilterChoice initialFilter = (GuideFilter.all, null),
    GuideChannel? currentChannel,
    GuideProgram? currentProgram,
    bool settle = true,
    bool pushAboveHost = false,
    LiveTvGuideBackController? backController,
  }) async {
    // Wide enough for a multi-hour window and tall enough for a dozen rows.
    // The guide sizes its own time density to whatever surface it is given.
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // Embedded mode drops the guide's own Scaffold because the host supplies it.
    final guide = _hosted(
      LiveTvGuideScreen(
        now: now ?? () => _fixtureNow,
        initialFilter: initialFilter,
        currentChannel: currentChannel,
        currentProgram: currentProgram,
        miniPlayerMode: miniPlayerMode,
        embedded: miniPlayerMode,
        onChannelSelected: miniPlayerMode ? (_) {} : null,
        onClose: miniPlayerMode ? () {} : null,
        backController: backController,
      ),
      embedded: miniPlayerMode,
    );
    final navigatorKey = pushAboveHost ? GlobalKey<NavigatorState>() : null;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: pushAboveHost ? const Scaffold(body: Text('Guide host')) : guide,
      ),
    );
    if (navigatorKey != null) {
      unawaited(navigatorKey.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => guide),
      ));
    }
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await _pumpFrames(tester);
    }
  }

  /// Focuses a row-0 cell at the seed time and then steps right once,
  /// which is the only move permitted to rewrite the anchor. Returns the
  /// anchor's offset in minutes from the window start.
  Future<int> establishAnchor(
    WidgetTester tester, {
    int seedMinutes = 120,
  }) async {
    final seedIndex = _cellIndexForRow(0, seedMinutes);
    _nodeLabelled(tester, 'GuideProgramRow0:$seedIndex').requestFocus();
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();

    final focused = _focusedCell();
    expect(focused, isNotNull);
    expect(focused!.row, 0);
    return _minutesIntoRowCell(0, focused.index);
  }

  Future<void> pressDown(WidgetTester tester, int times) async {
    for (var i = 0; i < times; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
    }
  }

  /// Asserts the measured on-device regression: after [presses] DOWN presses
  /// the horizontal viewport is byte-for-byte where it started and the
  /// selection is still on the cell holding the anchor. Six presses drifted by
  /// about an hour. Forty-five collapsed onto the row's first cell.
  Future<void> expectNoDrift(WidgetTester tester, int presses) async {
    await pumpGuide(tester);
    final anchorMinutes = await establishAnchor(tester);
    final before = _horizontalOffsets(tester);
    expect(before, isNotEmpty);

    await pressDown(tester, presses);

    expect(_horizontalOffsets(tester), before);

    // Without this the offset check alone would pass on a guide that never
    // moved at all, which isn't what the regression was about.
    final focused = _focusedCell();
    expect(focused, isNotNull, reason: 'focus left the grid');
    expect(focused!.row, presses);
    expect(
      focused.index,
      _cellIndexForRow(presses, anchorMinutes),
      reason: 'the selection drifted away from the anchor in time',
    );
  }

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'OK selects a group once and search preserves the player lineup',
    (tester) async {
      final prefs = GetIt.instance<UserPreferences>();
      await prefs.set(
        UserPreferences.liveTvCategoryDisplay,
        LiveTvCategoryDisplay.both,
      );
      channelCount = 4;
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({
          'ch0': {'Local'},
          'ch1': {'Local'},
          'ch2': {'Other'},
        }),
      );
      List<String>? playbackIds;
      String? station;
      GuideFilterChoice? playerFilter;
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => LiveTvGuideScreen(now: () => _fixtureNow)),
          GoRoute(
            path: Destinations.liveTvPlayer,
            builder: (_, state) {
              final args = state.extra as Map;
              final channels = args['channels'] as List<GuideChannel>;
              playbackIds = channels.map((channel) => channel.id).toList();
              station = channels[args['startIndex'] as int].id;
              playerFilter = args['guideFilter'] as GuideFilterChoice;
              return const Scaffold(body: Text('Player'));
            },
          ),
        ],
      );
      addTearDown(router.dispose);
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
        ),
      );
      await _pumpFrames(tester);

      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      final option = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'Local'),
      );
      option.focusNode!.requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await _pumpFrames(tester);
      expect(find.byType(GuideFilterPicker), findsNothing);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      await _pumpFrames(tester);
      expect(playbackIds, isNull);

      final search = tester.widget<LocalSearchField>(
        find.byType(LocalSearchField),
      );
      search.controller.text = 'Channel 1';
      await _pumpFrames(tester);
      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      expect(find.byType(GuideFilterPicker), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _pumpFrames(tester);
      expect(find.byType(GuideFilterPicker), findsNothing);
      expect(search.controller.text, 'Channel 1');
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await _pumpFrames(tester);
      expect(station, 'ch1');
      expect(playbackIds, ['ch0', 'ch1']);
      expect(playerFilter, (GuideFilter.all, 'Local'));
    },
  );

  testWidgetsWithLayout(InterfaceLayout.tv, 'an open picker can select Favorites after groups are hidden', (
    tester,
  ) async {
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.both,
    );
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
    );
    await pumpGuide(tester);
    await tester.tap(find.byTooltip('Filters'));
    await _pumpFrames(tester);
    expect(find.widgetWithText(ListTile, 'Local'), findsOneWidget);

    await prefs.set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.programmes,
    );
    await _pumpFrames(tester);
    expect(find.widgetWithText(ListTile, 'Local'), findsNothing);
    await tester.tap(find.widgetWithText(ListTile, 'Favorites'));
    await _pumpFrames(tester);

    expect(find.byType(GuideFilterPicker), findsNothing);
    final rail = tester.widget<EpgFilterRail>(find.byType(EpgFilterRail));
    expect(rail.labels[rail.selectedIndex], 'Favorites');
    expect(rail.focusNodeFor(rail.selectedIndex).hasFocus, isTrue);
  });

  for (final changePreference in [true, false]) {
    testWidgetsWithLayout(
      InterfaceLayout.tv,
      'focus follows Browse to the filter rail (preference: $changePreference)',
      (tester) async {
        final prefs = GetIt.instance<UserPreferences>();
        await prefs.set(
          UserPreferences.liveTvCategoryDisplay,
          LiveTvCategoryDisplay.both,
        );
        var now = DateTime(2026, 1, 10, 10);
        _fixtureWindowStart = guideLeftEdge(now);
        when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
          (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
        );
        await pumpGuide(tester, now: () => now);
        _nodeLabelled(tester, 'GuideBrowse').requestFocus();
        await tester.pump();
        expect(_focusedLabel(), 'GuideBrowse');

        if (changePreference) {
          await prefs.set(
            UserPreferences.liveTvCategoryDisplay,
            LiveTvCategoryDisplay.programmes,
          );
        } else {
          when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
            (_) async => const ChannelGroupLineup({}),
          );
          now = now.add(const Duration(hours: 1));
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        }
        await _pumpFrames(tester);

        expect(find.byTooltip('Filters'), findsNothing);
        final rail = tester.widget<EpgFilterRail>(find.byType(EpgFilterRail));
        expect(rail.focusNodeFor(rail.selectedIndex).hasPrimaryFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await _pumpFrames(tester);
        expect(rail.focusNodeFor(rail.selectedIndex + 1).hasPrimaryFocus, isTrue);
      },
    );
  }

  testWidgetsWithLayout(InterfaceLayout.tv, 'TV focus reaches every picker group and returns to search', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.groups,
    );
    final groups = [
      for (var i = 1; i <= 100; i++) 'Group ${i.toString().padLeft(3, '0')}',
    ];
    when(() => liveTvApi.getChannelGroups(userId: 'user'))
        .thenAnswer((_) async => ChannelGroupLineup({'ch0': groups.toSet()}));
    await pumpGuide(tester);
    await tester.tap(find.byTooltip('Filters'));
    await _pumpFrames(tester);
    final picker = find.byType(GuideFilterPicker);
    final search = tester.widget<LocalSearchField>(
      find.descendant(of: picker, matching: find.byType(LocalSearchField)),
    );
    search.focusNode.requestFocus();
    await tester.pump();
    expect(search.focusNode.hasFocus, isTrue);

    final reached = <String>{};
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
    for (var press = 0; press < groups.length + 3; press++) {
      if (press > 0) {
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final focused = tester
          .widgetList<ListTile>(
            find.descendant(of: picker, matching: find.byType(ListTile)),
          )
          .where((tile) => tile.focusNode?.hasPrimaryFocus == true)
          .firstOrNull;
      final label = focused?.title;
      if (label is Text) reached.add(label.data!);
      if (label is Text && label.data == groups.last) break;
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
    expect(reached, containsAll(groups));
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await _pumpFrames(tester);
    expect(picker, findsNothing);
    expect(find.text(groups.last), findsOneWidget);

    await tester.tap(find.byTooltip('Filters'));
    await _pumpFrames(tester);
    final lastChoice = find.widgetWithText(ListTile, groups.last);
    expect(
      tester.widget<ListTile>(lastChoice).focusNode?.hasPrimaryFocus,
      isTrue,
    );
    final pickerSearch = tester.widget<LocalSearchField>(
      find.descendant(of: picker, matching: find.byType(LocalSearchField)),
    );
    for (
      var press = 0;
      press < groups.length + 3 && !pickerSearch.focusNode.hasFocus;
      press++
    ) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(pickerSearch.focusNode.hasFocus, isTrue);

    pickerSearch.controller.text = groups.first;
    await _pumpFrames(tester);
    final onlyResult = find.descendant(
      of: picker,
      matching: find.byType(ListTile),
    );
    expect(onlyResult, findsOneWidget);
    final keyboard = tester.state<CustomTVTextFieldState>(
      find.descendant(of: picker, matching: find.byType(CustomTVTextField)),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await _pumpFrames(tester);
    expect(keyboard.isKeyboardVisible, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _pumpFrames(tester);
    expect(keyboard.isKeyboardVisible, isFalse);
    expect(pickerSearch.focusNode.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    expect(tester.widget<ListTile>(onlyResult).focusNode?.hasPrimaryFocus, isTrue);
    expect(
      find.descendant(of: onlyResult, matching: find.text(groups.first)),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await _pumpFrames(tester);
    expect(pickerSearch.focusNode.hasPrimaryFocus, isTrue);
  });

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'Browse keeps focus when the in-player lineup finishes loading',
    (tester) async {
      deferredChannelId = 'ch0';
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
      );
      await pumpGuide(
        tester,
        miniPlayerMode: true,
        currentChannel: GuideChannel.fromRawItem(_channelRaw(0)),
        settle: false,
      );
      expect(releaseDeferredGuide, isNotEmpty);
      _nodeLabelled(tester, 'GuideMiniPlayer').requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideBrowse');

      deferredChannelId = null;
      for (final release in releaseDeferredGuide.toList()) {
        release();
      }
      await _pumpFrames(tester);
      expect(
        find.byWidgetPredicate(
          (widget) => widget is EpgProgramCell && widget.title == 'ch0 show 0',
        ),
        findsOneWidget,
      );
      expect(_focusedLabel(), 'GuideBrowse');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await _pumpFrames(tester);
      expect(find.byType(GuideFilterPicker), findsOneWidget);
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'the open picker keeps a D-pad target when the focused group disappears',
    (tester) async {
      final prefs = GetIt.instance<UserPreferences>();
      await prefs.set(
        UserPreferences.liveTvCategoryDisplay,
        LiveTvCategoryDisplay.both,
      );
      var now = DateTime(2026, 1, 10, 10);
      _fixtureWindowStart = guideLeftEdge(now);
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({
          'ch0': {'Local'},
          'ch1': {'Other'},
        }),
      );
      await pumpGuide(
        tester,
        now: () => now,
        initialFilter: (GuideFilter.all, 'Local'),
      );
      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      final picker = find.byType(GuideFilterPicker);
      final local = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'Local'),
      );
      expect(local.focusNode!.hasPrimaryFocus, isTrue);

      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({'ch1': {'Other'}}),
      );
      now = now.add(const Duration(hours: 1));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pumpFrames(tester);

      expect(find.widgetWithText(ListTile, 'Local'), findsNothing);
      expect(find.widgetWithText(ListTile, 'Other'), findsOneWidget);
      final search = tester.widget<LocalSearchField>(
        find.descendant(of: picker, matching: find.byType(LocalSearchField)),
      );
      final active = FocusManager.instance.primaryFocus;
      final rows = tester.widgetList<ListTile>(
        find.descendant(of: picker, matching: find.byType(ListTile)),
      );
      expect(
        identical(active, search.focusNode) ||
            rows.any((row) => identical(row.focusNode, active)),
        isTrue,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      expect(FocusManager.instance.primaryFocus, isNot(same(active)));
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await _pumpFrames(tester);
      expect(picker, findsNothing);
    },
  );

  testWidgetsWithLayout(InterfaceLayout.tv, 'the remote opens and navigates the full-screen in-player picker', (
    tester,
  ) async {
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
    );
    await pumpGuide(tester, miniPlayerMode: true);
    tester.view.physicalSize = const Size(600, 450);
    await _pumpFrames(tester);

    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await _pumpFrames(tester);
    }

    await press(LogicalKeyboardKey.arrowUp);
    await press(LogicalKeyboardKey.arrowLeft);
    expect(_focusedLabel(), 'GuideBrowse');
    await press(LogicalKeyboardKey.select);

    final picker = find.byType(GuideFilterPicker);
    expect(tester.widget<GuideFilterPicker>(picker).sidePanel, isFalse);
    final search = tester.widget<LocalSearchField>(
      find.descendant(of: picker, matching: find.byType(LocalSearchField)),
    );
    final all = tester.widget<ListTile>(
      find.descendant(
        of: picker,
        matching: find.byKey(const ValueKey<GuideFilterChoice>((GuideFilter.all, null))),
      ),
    );
    if (!search.focusNode.hasPrimaryFocus) {
      await press(LogicalKeyboardKey.arrowDown);
    }
    expect(search.focusNode.hasPrimaryFocus, isTrue);
    await press(LogicalKeyboardKey.arrowDown);
    expect(all.focusNode!.hasPrimaryFocus, isTrue);
    await press(LogicalKeyboardKey.select);
    expect(picker, findsNothing);

    await press(LogicalKeyboardKey.arrowUp);
    await press(LogicalKeyboardKey.arrowLeft);
    expect(_focusedLabel(), 'GuideBrowse');
    await press(LogicalKeyboardKey.select);
    expect(picker, findsOneWidget);
    await press(LogicalKeyboardKey.escape);
    expect(picker, findsNothing);
    expect(_focusedLabel(), 'GuideBrowse');
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'the focused selection has an outline in the modal TV picker', (
    tester,
  ) async {
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
    );
    await pumpGuide(tester, miniPlayerMode: true);
    tester.view.physicalSize = const Size(600, 450);
    await _pumpFrames(tester);
    await tester.tap(find.byTooltip('Filters'));
    await _pumpFrames(tester);
    final picker = find.byType(GuideFilterPicker);
    expect(tester.widget<GuideFilterPicker>(picker).sidePanel, isFalse);
    final selected = find.descendant(
      of: picker,
      matching: find.byWidgetPredicate((widget) => widget is ListTile && widget.selected),
    );
    final search = tester.widget<LocalSearchField>(
      find.descendant(of: picker, matching: find.byType(LocalSearchField)),
    );
    search.focusNode.requestFocus();
    await tester.pump();
    final selectedRow = tester.widget<ListTile>(selected);
    expect(selectedRow.selectedTileColor, AppColorScheme.accent);
    expect(selectedRow.selectedColor, AppColorScheme.onAccent);
    expect((selectedRow.shape as RoundedRectangleBorder).side.style, BorderStyle.none);

    selectedRow.focusNode!.requestFocus();
    await tester.pump();

    expect(selectedRow.focusNode!.hasPrimaryFocus, isTrue);
    expect(
      (tester.widget<ListTile>(selected).shape as RoundedRectangleBorder).side.style,
      BorderStyle.solid,
    );
  });
  testWidgetsWithLayout(InterfaceLayout.tv, 'Backspace dismisses a picker whose TV Search is idle', (
    tester,
  ) async {
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
    );
    await pumpGuide(tester);
    await tester.tap(find.byTooltip('Filters'));
    await _pumpFrames(tester);
    final picker = find.byType(GuideFilterPicker);
    final search = tester.widget<LocalSearchField>(
      find.descendant(of: picker, matching: find.byType(LocalSearchField)),
    );
    search.focusNode.requestFocus();
    await tester.pump();
    expect(search.focusNode.hasPrimaryFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await _pumpFrames(tester);

    expect(picker, findsNothing);
    expect(find.byType(LiveTvGuideScreen), findsOneWidget);
  });
  for (final (legacyAndroid, earlyPop) in [(false, false), (true, false), (false, true)]) {
    testWidgetsWithLayout(
      InterfaceLayout.tv,
      'Android Back closes the picker keyboard first (API 32: $legacyAndroid, early pop: $earlyPop)',
      (tester) async {
        when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
          (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
        );
        bool appBackHandler(KeyEvent event) {
          if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.goBack) {
            return false;
          }
          DialogBackSuppressor.newBackPress();
          return DialogBackSuppressor.handleAppKeyboardBack(event, isAndroid: true);
        }
        HardwareKeyboard.instance.addHandler(appBackHandler);
        addTearDown(() {
          HardwareKeyboard.instance.removeHandler(appBackHandler);
          DialogBackSuppressor.newBackPress();
        });

        Future<void> back() async {
          // The Android simulator needs a mapped scan code for logical Back.
          await tester.sendKeyDownEvent(
            LogicalKeyboardKey.goBack,
            physicalKey: PhysicalKeyboardKey.escape,
          );
          if (earlyPop && !DialogBackSuppressor.consume()) {
            await tester.binding.handlePopRoute();
          }
          final handled = await tester.sendKeyUpEvent(
            LogicalKeyboardKey.goBack,
            physicalKey: PhysicalKeyboardKey.escape,
          );
          if (!earlyPop && (!legacyAndroid || !handled) && !DialogBackSuppressor.consume()) {
            await tester.binding.handlePopRoute();
          }
          await _pumpFrames(tester);
        }

        await pumpGuide(tester, pushAboveHost: true);
        await tester.tap(find.byTooltip('Filters'));
        await _pumpFrames(tester);
        final picker = find.byType(GuideFilterPicker);
        final search = tester.widget<LocalSearchField>(
          find.descendant(of: picker, matching: find.byType(LocalSearchField)),
        );
        search.focusNode.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await _pumpFrames(tester);
        final keyboard = tester.state<CustomTVTextFieldState>(
          find.descendant(of: picker, matching: find.byType(CustomTVTextField)),
        );
        expect(keyboard.isKeyboardVisible, isTrue);

        await back();
        expect(picker, findsOneWidget);
        expect(keyboard.isKeyboardVisible, isFalse);
        await back();
        expect(picker, findsNothing);
        final guide = find.byType(LiveTvGuideScreen);
        expect(guide, findsOneWidget);

        final guideSearch = find.descendant(
          of: guide,
          matching: find.byType(LocalSearchField),
        );
        tester.widget<LocalSearchField>(guideSearch).focusNode.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await _pumpFrames(tester);
        final guideKeyboard = tester.state<CustomTVTextFieldState>(
          find.descendant(of: guideSearch, matching: find.byType(CustomTVTextField)),
        );
        expect(guideKeyboard.isKeyboardVisible, isTrue);
        await back();
        expect(guideKeyboard.isKeyboardVisible, isFalse);
        expect(find.text('Guide host'), findsNothing);
        expect(guide, findsOneWidget);
      },
    );
  }

  testWidgetsWithLayout(InterfaceLayout.desktop, 'an open side picker keeps its guide offset on desktop resize', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.epgMobileView,
      EpgMobileView.list,
    );
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
    );
    await pumpGuide(tester);
    tester.view.physicalSize = const Size(590, 700);
    await _pumpFrames(tester);
    final channel = find.text('Channel 0');
    final restingX = tester.getTopLeft(channel).dx;

    tester.view.physicalSize = const Size(900, 700);
    await _pumpFrames(tester);
    await tester.tap(find.byTooltip('Filters'));
    await _pumpFrames(tester);
    tester.view.physicalSize = const Size(590, 700);
    await _pumpFrames(tester);

    expect(find.byType(GuideFilterPicker), findsOneWidget);
    expect(tester.getTopLeft(channel).dx, greaterThan(restingX + 20));
  });

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'Android Escape closes only the picker without consuming the next system Back',
    (tester) async {
      DialogBackSuppressor.newBackPress();
      addTearDown(DialogBackSuppressor.newBackPress);
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
      );
      await pumpGuide(tester, pushAboveHost: true);
      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      expect(find.byType(GuideFilterPicker), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _pumpFrames(tester);

      expect(find.byType(GuideFilterPicker), findsNothing);
      expect(find.byType(LiveTvGuideScreen), findsOneWidget);
      expect(DialogBackSuppressor.consume(), isFalse);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'the native Android TV keyboard leaves a guide search result visible',
    (tester) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.keyboardStyle,
        KeyboardStyle.native,
      );
      await pumpGuide(tester);
      tester.view.physicalSize = const Size(960, 540);
      await _pumpFrames(tester);

      final searchFinder = find.byType(LocalSearchField);
      final search = tester.widget<LocalSearchField>(searchFinder);
      search.focusNode.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await _pumpFrames(tester);
      final keyboard = tester.state<CustomTVTextFieldState>(
        find.descendant(of: searchFinder, matching: find.byType(CustomTVTextField)),
      );
      expect(keyboard.isKeyboardVisible, isTrue);

      search.controller.text = 'Channel 37';
      tester.view.viewInsets = const FakeViewPadding(bottom: 420);
      await _pumpFrames(tester);

      expect(tester.takeException(), isNull);
      expect(find.widgetWithText(ListTile, 'Channel 37').hitTestable(), findsOneWidget);
      expect(keyboard.isKeyboardVisible, isTrue);

      search.controller.text = 'Channel';
      await _pumpFrames(tester);

      // The remote can move focus as the keyboard is being dismissed.
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await _pumpFrames(tester);
      expect(keyboard.isKeyboardVisible, isFalse);
      expect(search.focusNode.hasPrimaryFocus, isTrue);
      final firstResult = find.widgetWithText(ListTile, 'Channel 0');
      final scrollable = find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      );
      tester.state<ScrollableState>(scrollable).position.jumpTo(100);
      await tester.pump();
      expect(firstResult.hitTestable(), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideChannel:0');
      expect(firstResult.hitTestable(), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideChannel:1');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideChannel:0');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _pumpFrames(tester);
      expect(search.focusNode.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideChannel:0');
      expect(firstResult.hitTestable(), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _pumpFrames(tester);
      expect(search.focusNode.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await _pumpFrames(tester);
      expect(keyboard.isKeyboardVisible, isTrue);

      await tester.testTextInput.receiveAction(TextInputAction.done);
      tester.view.resetViewInsets();
      await _pumpFrames(tester);
      expect(keyboard.isKeyboardVisible, isFalse);
      expect(search.focusNode.hasPrimaryFocus, isTrue);
      expect(firstResult, findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideWindowBar:0');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideChannel:0');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  for (final selectDuringRestore in [true, false]) {
    testWidgetsWithLayout(
      InterfaceLayout.tv,
      'compact Search tunes the original station after a reorder (early: $selectDuringRestore)',
      (tester) async {
        addTearDown(userDataSync.reset);
        final preferences = GetIt.instance<UserPreferences>();
        await preferences.set(UserPreferences.keyboardStyle, KeyboardStyle.native);
        await preferences.set(
          UserPreferences.liveTvChannelSortBy,
          ChannelSortBy.favoritesFirst,
        );
        tester.view.physicalSize = const Size(960, 540);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        String? playedChannel;
        final router = GoRouter(routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => LiveTvGuideScreen(now: () => _fixtureNow),
          ),
          GoRoute(
            path: Destinations.liveTvPlayer,
            builder: (_, state) {
              final extra = state.extra! as Map<String, dynamic>;
              final channels = extra['channels'] as List<GuideChannel>;
              playedChannel = channels[extra['startIndex'] as int].id;
              return const Scaffold(body: Text('Player'));
            },
          ),
        ]);
        addTearDown(router.dispose);
        await tester.pumpWidget(MaterialApp.router(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ));
        await _pumpFrames(tester);

        final searchFinder = find.byType(LocalSearchField);
        final search = tester.widget<LocalSearchField>(searchFinder);
        search.focusNode.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await _pumpFrames(tester);
        search.controller.text = 'Channel';
        tester.view.viewInsets = const FakeViewPadding(bottom: 420);
        await _pumpFrames(tester);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await _pumpFrames(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await _pumpFrames(tester);

        final station = find.widgetWithText(ListTile, 'Channel 0');
        expect(tester.widget<ListTile>(station).focusNode?.hasPrimaryFocus, isTrue);
        expect(find.widgetWithText(ListTile, 'Channel 35'), findsNothing);

        for (var index = 1; index <= 35; index++) {
          userDataSync.publish('ch$index', {'IsFavorite': true});
        }
        if (selectDuringRestore) {
          await tester.pump();
          expect(_focusedLabel(), 'GuideChannel:0');
        } else {
          await _pumpFrames(tester);
          expect(station.hitTestable(), findsOneWidget);
          expect(tester.widget<ListTile>(station).focusNode?.hasPrimaryFocus, isTrue);
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        expect(find.text('Player'), findsOneWidget);
        expect(playedChannel, 'ch0');
        expect(preferences.get(UserPreferences.liveTvLastChannelId), 'ch0');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'the TV side picker stays usable under a large native keyboard inset',
    (tester) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.keyboardStyle,
        KeyboardStyle.native,
      );
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
      );
      await pumpGuide(tester);
      tester.view.physicalSize = const Size(960, 540);
      await _pumpFrames(tester);
      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);

      final picker = find.byType(GuideFilterPicker);
      expect(tester.widget<GuideFilterPicker>(picker).sidePanel, isTrue);
      final searchFinder = find.descendant(
        of: picker,
        matching: find.byType(LocalSearchField),
      );
      final search = tester.widget<LocalSearchField>(searchFinder);
      search.focusNode.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await _pumpFrames(tester);
      final keyboard = tester.state<CustomTVTextFieldState>(
        find.descendant(of: searchFinder, matching: find.byType(CustomTVTextField)),
      );
      expect(keyboard.isKeyboardVisible, isTrue);
      search.controller.text = 'Local';
      tester.view.viewInsets = const FakeViewPadding(bottom: 480);
      await _pumpFrames(tester);

      expect(tester.takeException(), isNull);
      expect(searchFinder.hitTestable(), findsOneWidget);
      expect(keyboard.isKeyboardVisible, isTrue);

      search.controller.selection = const TextSelection.collapsed(offset: 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await _pumpFrames(tester);
      expect(picker, findsOneWidget);
      expect(search.controller.selection.baseOffset, 1);

      await tester.testTextInput.receiveAction(TextInputAction.done);
      tester.view.resetViewInsets();
      await _pumpFrames(tester);
      expect(search.focusNode.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      final group = find.widgetWithText(ListTile, 'Local');
      expect(tester.widget<ListTile>(group).focusNode?.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await _pumpFrames(tester);
      expect(picker, findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  for (final moveToTimeline in [false, true]) {
    testWidgetsWithLayout(
      InterfaceLayout.tv,
      'Select keeps the reordered station during navigation '
      '(move to timeline: $moveToTimeline)',
      (tester) async {
        if (!moveToTimeline) channelCount = 2;
        addTearDown(userDataSync.reset);
        final preferences = GetIt.instance<UserPreferences>();
        await preferences.set(
          UserPreferences.liveTvChannelSortBy,
          ChannelSortBy.favoritesFirst,
        );
        tester.view.physicalSize = const Size(900, 700);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        String? playedChannel;
        final router = GoRouter(routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => LiveTvGuideScreen(now: () => _fixtureNow),
          ),
          GoRoute(
            path: Destinations.liveTvPlayer,
            builder: (_, state) {
              final extra = state.extra! as Map<String, dynamic>;
              final channels = extra['channels'] as List<GuideChannel>;
              playedChannel = channels[extra['startIndex'] as int].id;
              return const Scaffold(body: Text('Player'));
            },
          ),
        ]);
        addTearDown(router.dispose);
        await tester.pumpWidget(MaterialApp.router(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ));
        await _pumpFrames(tester);
        _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
        await tester.pump();
        expect(_focusedLabel(), 'GuideChannel:0');

        for (var i = 1; i < channelCount; i++) {
          userDataSync.publish('ch$i', {'IsFavorite': true});
        }
        if (moveToTimeline) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
          await tester.pump();
          expect(_focusedLabel(), 'GuideChannel:0');
        } else {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await _pumpFrames(tester);
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await _pumpFrames(tester);

        expect(find.text('Player'), findsOneWidget);
        expect(playedChannel, 'ch0');
        expect(preferences.get(UserPreferences.liveTvLastChannelId), 'ch0');
      },
    );
  }

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'an older rebind cannot cancel the replacement rebind for the same station',
    (tester) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvChannelSortBy,
        ChannelSortBy.favoritesFirst,
      );
      await pumpGuide(tester);
      _nodeLabelled(tester, 'GuideChannel:1').requestFocus();
      await tester.pumpAndSettle();
      expect(_focusedLabel(), 'GuideChannel:1');

      userDataSync.publish('ch7', {'IsFavorite': true});
      _nodeLabelled(tester, 'GuideWindowBar:0').requestFocus();
      FocusManager.instance.applyFocusChangesIfNeeded();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      expect(_focusedLabel(), 'GuideWindowBar:1');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      FocusManager.instance.applyFocusChangesIfNeeded();
      expect(_focusedLabel(), 'GuideChannel:2');
      userDataSync.publish('ch8', {'IsFavorite': true});
      await _pumpFrames(tester);

      expect(_focusedLabel(), 'GuideChannel:3');
      expect(tester.widget<EpgHeroPreview>(find.byType(EpgHeroPreview)).title, 'Channel 1');
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.desktop,
    'narrow guide keeps Recordings focused when a category page arrives',
    (tester) async {
      channelCount = 201;
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.epgMobileView,
        EpgMobileView.grid,
      );
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
      );
      final lastPage = Completer<void>();
      var lastPageStarted = false;
      when(
        () => liveTvApi.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          isSports: true,
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((invocation) async {
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        if (ids.contains('ch200')) {
          lastPageStarted = true;
          await lastPage.future;
        }
        return {
          'Items': [
            for (final id in ids.take(24))
              for (final program in _programsFor(id))
                {...program, 'IsSports': true},
          ],
        };
      });

      await pumpGuide(tester, initialFilter: (GuideFilter.sports, null));
      tester.view.physicalSize = const Size(580, 720);
      await _pumpFrames(tester);
      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      final picker = find.byType(GuideFilterPicker);
      final vm = tester.widget<GuideFilterPicker>(picker).vm;
      Navigator.of(tester.element(picker)).pop();
      await _pumpFrames(tester);

      await establishAnchor(tester);
      final page = vm.loadMorePrograms();
      expect(lastPageStarted, isTrue);
      final recordings = _nodeLabelled(tester, 'GuideWindowBar:5');
      recordings.requestFocus();
      await tester.pump();
      expect(recordings.hasPrimaryFocus, isTrue);

      lastPage.complete();
      await page;
      await _pumpFrames(tester);
      expect(vm.filteredChannels.last.id, 'ch200');
      expect(recordings.hasPrimaryFocus, isTrue);
    },
  );

  testWidgets('landscape search can scroll to Retry without losing its group', (
    tester,
  ) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.phone);
    addTearDown(
      () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
    );
    channelCount = _deferredChannelCount;
    var groupRequests = 0;
    when(() => liveTvApi.getChannelGroups(userId: 'user'))
        .thenAnswer((_) async {
          if (++groupRequests > 1) throw TimeoutException('group request');
          return ChannelGroupLineup({
            for (var i = 0; i < 55; i++) 'ch$i': {'Local'},
          });
        });
    await pumpGuide(tester, initialFilter: (GuideFilter.all, 'Local'));
    tester.view.physicalSize = const Size(720, 370);
    await _pumpFrames(tester);
    var failSearch = true;
    when(
      () => liveTvApi.getGuide(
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
      if (failSearch) {
        throw Exception(
          'The listings service did not return the requested schedule.',
        );
      }
      final ids = invocation.namedArguments[#channelIds] as List<String>;
      return {
        'Items': [for (final id in ids) ..._programsFor(id)],
      };
    });

    await tester.enterText(find.byType(TextField), 'Channel 54');
    tester.view.viewInsets = const FakeViewPadding(bottom: 275);
    await _pumpFrames(tester);

    expect(tester.takeException(), isNull);
    final retry = find.widgetWithText(OutlinedButton, 'Retry');
    expect(retry.hitTestable(), findsNothing);
    final scrollView = find
        .ancestor(of: retry, matching: find.byType(SingleChildScrollView))
        .first;
    await tester.drag(scrollView, const Offset(0, -75));
    await _pumpFrames(tester);
    expect(retry.hitTestable(), findsOneWidget);

    failSearch = false;
    await tester.tap(retry);
    await _pumpFrames(tester);
    expect(retry, findsNothing);
    expect(find.widgetWithText(ListTile, 'Channel 54'), findsOneWidget);
    expect(groupRequests, 1);

    tester.view.resetViewInsets();
    await _pumpFrames(tester);
    await tester.tap(find.byTooltip('Filters'));
    await _pumpFrames(tester);
    final picker = tester.widget<GuideFilterPicker>(
      find.byType(GuideFilterPicker),
    );
    expect(picker.vm.filterChoice, (GuideFilter.all, 'Local'));
  });

  testWidgets(
    'category search waits for the current lookup before showing empty',
    (tester) async {
      channelCount = 202;
      final oldSearch = Completer<Map<String, dynamic>>();
      final currentSearch = Completer<Map<String, dynamic>>();
      final lookups = <String>[];
      when(
        () => liveTvApi.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          isSports: true,
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((invocation) async {
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        if (ids.length == 1 &&
            (ids.single == 'ch200' || ids.single == 'ch201')) {
          lookups.add(ids.single);
          return ids.single == 'ch200'
              ? oldSearch.future
              : currentSearch.future;
        }
        return {
          'Items': [
            for (final id in ids)
              for (final program in _programsFor(id))
                {...program, 'IsSports': true},
          ],
        };
      });
      await pumpGuide(tester, initialFilter: (GuideFilter.sports, null));
      final search = tester.widget<LocalSearchField>(
        find.byType(LocalSearchField),
      );
      final spinner = find.byType(CircularProgressIndicator);
      final empty = find.text('No channels found');

      search.controller.text = 'Channel 200';
      await _pumpFrames(tester);
      expect(lookups, ['ch200']);
      expect(spinner, findsOneWidget);
      expect(empty, findsNothing);

      search.controller.text = 'Channel 201';
      await _pumpFrames(tester);
      expect(lookups, ['ch200', 'ch201']);
      oldSearch.complete({
        'Items': [
          for (final program in _programsFor('ch200'))
            {...program, 'IsSports': true},
        ],
      });
      await _pumpFrames(tester);
      expect(spinner, findsOneWidget);
      expect(empty, findsNothing);

      currentSearch.complete({'Items': <dynamic>[]});
      await _pumpFrames(tester);
      expect(spinner, findsNothing);
      expect(empty, findsOneWidget);
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.desktop,
    'DOWN from the filters reveals the offscreen Now/Next row on narrow desktop',
    (tester) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.epgMobileView,
        EpgMobileView.list,
      );
      await pumpGuide(tester);
      tester.view.physicalSize = const Size(580, 720);
      await _pumpFrames(tester);

      _nodeLabelled(tester, 'GuideFilter:0').requestFocus();
      await tester.pump();
      final cards = find.byWidgetPredicate(
        (widget) => widget is ListView && widget.scrollDirection == Axis.vertical,
      );
      await tester.drag(cards, const Offset(0, -1100));
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideFilter:0');
      expect(find.text('Channel 0'), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideChannel:0');
      expect(find.text('Channel 0'), findsOneWidget);
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.phone,
    'Now/Next reserves No program data for empty listings on a past date',
    (tester) async {
      final now = DateTime(2026, 1, 10, 10, 30);
      final past = DateTime(2026, 1, 9);
      final pastStart = DateTime(past.year, past.month, past.day, now.hour);
      final requestedStarts = <DateTime>[];
      _fixtureWindowStart = guideLeftEdge(now);
      channelCount = 2;
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.epgMobileView,
        EpgMobileView.list,
      );
      when(
        () => liveTvApi.getGuide(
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
        final start = invocation.namedArguments[#startDate] as DateTime;
        requestedStarts.add(start);
        final channelWithListings = start == pastStart ? 'ch0' : 'ch1';
        return {
          'Items': ids.contains(channelWithListings)
              ? _programsFor(channelWithListings)
              : [],
        };
      });
      await pumpGuide(tester, now: () => now);
      tester.view.physicalSize = const Size(420, 740);
      await _pumpFrames(tester);

      final channelZero = find.widgetWithText(EpgNowNextCard, 'Channel 0');
      final channelOne = find.widgetWithText(EpgNowNextCard, 'Channel 1');
      final missing = find.text('No program data');
      expect(find.descendant(of: channelZero, matching: missing), findsOneWidget);
      expect(find.descendant(of: channelOne, matching: missing), findsNothing);

      await tester.tap(find.byIcon(Icons.calendar_today));
      await tester.pumpAndSettle();
      _fixtureWindowStart = pastStart;
      Navigator.of(tester.element(find.byType(DatePickerDialog))).pop(past);
      await _pumpFrames(tester);

      expect(requestedStarts, contains(pastStart));
      expect(channelZero, findsOneWidget);
      expect(channelOne, findsOneWidget);
      expect(find.descendant(of: channelZero, matching: missing), findsNothing);
      expect(find.descendant(of: channelOne, matching: missing), findsOneWidget);
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'Page Down is safe when Search removes the focused row',
    (tester) async {
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
      );
      await pumpGuide(tester);
      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      final picker = find.byType(GuideFilterPicker);
      final vm = tester.widget<GuideFilterPicker>(picker).vm;
      Navigator.of(tester.element(picker)).pop();
      await _pumpFrames(tester);
      final row = _nodeLabelled(tester, 'GuideChannel:0');
      row.requestFocus();
      await tester.pump();
      expect(row.hasPrimaryFocus, isTrue);

      vm.setChannelQuery('No channel has this name');
      expect(vm.filteredChannels, isEmpty);
      expect(row.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await _pumpFrames(tester);

      expect(tester.takeException(), isNull);
      expect(find.text('No channels found'), findsOneWidget);
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'six TV Down presses preserve the timeline selection',
    (tester) async {
      await expectNoDrift(tester, 6);
    },
  );

  testWidgets('six DOWN presses leave the horizontal offset untouched', (
    tester,
  ) async {
    await expectNoDrift(tester, 6);
  });

  testWidgetsWithLayout(InterfaceLayout.desktop, 'restores the last channel after an opening window reload', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvLastChannelId,
      'ch3',
    );
    deferredChannelId = 'ch0';
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: LiveTvGuideScreen(now: () => _fixtureNow),
      ),
    );
    await _pumpFrames(tester);
    expect(releaseDeferredGuide, hasLength(1));

    tester.view.physicalSize = const Size(1900, 900);
    await tester.pump();
    releaseDeferredGuide.removeAt(0)();
    await _pumpFrames(tester);
    expect(releaseDeferredGuide, hasLength(1));

    deferredChannelId = null;
    releaseDeferredGuide.removeAt(0)();
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:3');
  });

  final moveDuringNowNextRebind = ValueVariant<bool>({false, true});
  testWidgetsWithLayout(InterfaceLayout.desktop, 'Now/Next Select follows channel focus during a favorite reorder', (
    tester,
  ) async {
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.epgMobileView, EpgMobileView.list);
    await prefs.set(UserPreferences.liveTvChannelSortBy, ChannelSortBy.favoritesFirst);
    tester.view.physicalSize = const Size(580, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? tuned;
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => LiveTvGuideScreen(now: () => _fixtureNow)),
      GoRoute(
        path: Destinations.liveTvPlayer,
        builder: (_, state) {
          final extras = state.extra as Map;
          final lineup = extras['channels'] as List<GuideChannel>;
          tuned = lineup[extras['startIndex'] as int].id;
          return const Scaffold(body: Text('Player'));
        },
      ),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      routerConfig: router,
    ));
    await tester.pumpAndSettle();
    expect(find.byType(EpgNowNextCard), findsWidgets);
    _nodeLabelled(tester, 'GuideChannel:1').requestFocus();
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideChannel:1');

    userDataSync.publish('ch7', {'IsFavorite': true});
    await tester.pump();
    expect(tester.widget<EpgNowNextCard>(find.byType(EpgNowNextCard).first).channelName, 'Channel 7');
    final move = moveDuringNowNextRebind.currentValue!;
    if (move) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      expect(_nodeLabelled(tester, 'GuideChannel:0').hasPrimaryFocus, isTrue);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();

    expect(tuned, move ? 'ch7' : 'ch1');
  }, variant: moveDuringNowNextRebind);

  testWidgetsWithLayout(InterfaceLayout.desktop, 'DOWN reveals a still-mounted Now/Next card', (tester) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.epgMobileView,
      EpgMobileView.list,
    );
    await pumpGuide(tester);
    tester.view.physicalSize = const Size(580, 720);
    await _pumpFrames(tester);

    _nodeLabelled(tester, 'GuideFilter:0').requestFocus();
    await tester.pump();
    final cards = find.byWidgetPredicate(
      (widget) => widget is ListView && widget.scrollDirection == Axis.vertical,
    );
    final firstChannel = find.byKey(const ValueKey('ch0'), skipOffstage: false);
    final list = tester.widget<ListView>(cards);
    final viewportTop = tester.getTopLeft(cards).dy;
    final cardBottom = tester.getRect(firstChannel).bottom;
    list.controller!.jumpTo(cardBottom - viewportTop + 1);
    await tester.pump();
    expect(firstChannel, findsOneWidget);
    expect(tester.getRect(firstChannel).bottom, lessThan(viewportTop));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:0');
    expect(
      tester.getTopLeft(firstChannel).dy,
      greaterThanOrEqualTo(viewportTop),
    );
  });

  testWidgetsWithLayout(InterfaceLayout.desktop, 'the filters return to the last focused Now/Next card', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.epgMobileView,
      EpgMobileView.list,
    );
    await pumpGuide(tester);
    tester.view.physicalSize = const Size(580, 720);
    await _pumpFrames(tester);

    _nodeLabelled(tester, 'GuideChannel:3').requestFocus();
    await tester.pump();
    expect(_focusedLabel(), 'GuideChannel:3');
    _nodeLabelled(tester, 'GuideFilter:0').requestFocus();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:3');
  });

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'forty-five DOWN presses leave the horizontal offset untouched',
    (tester) async {
      await expectNoDrift(tester, 45);
    },
  );

  testWidgets('every row visited selects the cell holding the anchor', (
    tester,
  ) async {
    await pumpGuide(tester);
    final anchorMinutes = await establishAnchor(tester);

    for (var step = 1; step <= 12; step++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();

      final focused = _focusedCell();
      expect(focused, isNotNull, reason: 'focus left the grid at step $step');
      expect(focused!.row, step);
      expect(
        focused.index,
        _cellIndexForRow(step, anchorMinutes),
        reason: 'row $step drifted away from the anchor',
      );
    }
  });

  testWidgets('programme focus tracks every row in a long vertical sequence', (
    tester,
  ) async {
    await pumpGuide(tester);
    await establishAnchor(tester);

    for (var row = 1; row <= 20; row++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(_focusedCell()?.row, row);
    }
    for (var row = 19; row >= 0; row--) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(_focusedCell()?.row, row);
    }
  });

  testWidgets('landing on a clipped cell and on an oversized cell does not '
      'scroll', (tester) async {
    await pumpGuide(tester);
    final anchorMinutes = await establishAnchor(tester, seedMinutes: 100);
    final before = _horizontalOffsets(tester);
    final grid = find.ancestor(
      of: find.byType(EpgProgramCell).first,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.right,
      ),
    ).first;
    final position = tester.state<ScrollableState>(grid).position;
    expect(position.pixels, lessThan(position.maxScrollExtent));
    final viewport = tester.getRect(grid);

    // Row 3's hour-long cell around the anchor extends past the viewport's
    // right edge. Row 4 is a single cell wider than the viewport.
    for (var step = 1; step <= 4; step++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(_horizontalOffsets(tester), before, reason: 'row $step scrolled');
      if (step >= 3) {
        final node = _nodeLabelled(
          tester,
          'GuideProgramRow$step:${_cellIndexForRow(step, anchorMinutes)}',
        );
        final cell = find.descendant(
          of: find.byWidgetPredicate(
            (widget) => widget is Focus && widget.focusNode == node,
          ),
          matching: find.byType(EpgProgramCell),
        );
        final placement = find.ancestor(
          of: cell,
          matching: find.byType(Positioned),
        ).first;
        final rect = tester.getRect(placement);
        expect(rect.right, greaterThan(viewport.right));
        if (step == 4) expect(rect.width, greaterThan(viewport.width));
      }
    }

    final focused = _focusedCell();
    expect(focused, isNotNull);
    expect(focused!.row, 4);
    expect(focused.index, _cellIndexForRow(4, anchorMinutes));
  });

  /// Pumps a lineup one batch longer than the loader fetches, walks focus to
  /// the last loaded row (49), and leaves row 50's request outstanding.
  /// Returns the anchor's offset in minutes from the window start.
  Future<int> reachLoadedEdge(WidgetTester tester) async {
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

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'DOWN onto a loading row holds focus and consumes the key',
    (tester) async {
      final anchorMinutes = await reachLoadedEdge(tester);

      final handled = await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      expect(handled, isTrue);
      await _pumpFrames(tester);

      final focused = _focusedCell();
      expect(focused, isNotNull, reason: 'focus left the grid');
      expect(focused!.row, 49);
      expect(focused.index, _cellIndexForRow(49, anchorMinutes));
    },
  );

  testWidgets('a later UP supersedes the deferred DOWN', (tester) async {
    final anchorMinutes = await reachLoadedEdge(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    expect(_focusedCell()!.row, 49);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await _pumpFrames(tester);
    expect(_focusedCell()!.row, 48);

    await releaseGuideData(tester);

    final focused = _focusedCell();
    expect(focused, isNotNull);
    expect(focused!.row, 48, reason: 'the deferred DOWN fired anyway');
    expect(focused.index, _cellIndexForRow(48, anchorMinutes));
  });

  testWidgets('opening a dialog cancels the deferred DOWN', (tester) async {
    final anchorMinutes = await reachLoadedEdge(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    expect(_focusedCell()!.row, 49);

    // Select on the focused program opens the details dialog.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _pumpFrames(tester);
    expect(_alertDialog, findsOneWidget);

    await releaseGuideData(tester);
    expect(
      _focusedCell(),
      isNull,
      reason: 'the deferred DOWN pulled focus back into the grid',
    );

    Navigator.of(tester.element(_alertDialog)).pop();
    await _pumpFrames(tester);

    final focused = _focusedCell();
    expect(focused, isNotNull);
    expect(
      focused!.row,
      49,
      reason: 'the deferred DOWN fired after the dialog',
    );
    expect(focused.index, _cellIndexForRow(49, anchorMinutes));
  });

  testWidgets('the deferred DOWN applies when the row data arrives', (
    tester,
  ) async {
    final anchorMinutes = await reachLoadedEdge(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    expect(_focusedCell()!.row, 49);

    await releaseGuideData(tester);

    final focused = _focusedCell();
    expect(focused, isNotNull, reason: 'the deferred DOWN never fired');
    expect(focused!.row, 50);
    expect(focused.index, _cellIndexForRow(50, anchorMinutes));
  });

  testWidgets('UP from row zero climbs the controls row then the genre rail', (
    tester,
  ) async {
    await pumpGuide(tester);

    _nodeLabelled(tester, 'GuideProgramRow0:0').requestFocus();
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideWindowBar:0');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideFilter:0');
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'DOWN from the controls row re-enters the grid after a full '
      'reload put the rows back at the top', (tester) async {
    await pumpGuide(tester);
    _nodeLabelled(tester, 'GuideProgramRow0:0').requestFocus();
    await tester.pumpAndSettle();
    await pressDown(tester, 20);
    expect(_focusedCell()?.row, 20);

    // Cancelling a recording on the Cube reloaded the guide and brought the
    // rows back scrolled to the top while the guide still remembered row 20.
    // Put the rows in that state directly.
    for (final state in tester.stateList<ScrollableState>(
      find.byType(Scrollable),
    )) {
      if (state.position.axis == Axis.vertical && state.position.pixels > 0) {
        state.position.jumpTo(0);
      }
    }
    _nodeLabelled(tester, 'GuideWindowBar:1').requestFocus();
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();

    final label = _focusedLabel() ?? '';
    expect(
      label == 'GuideChannel:20' || label.startsWith('GuideProgramRow20:'),
      isTrue,
      reason: 'focus stayed on $label instead of entering row 20',
    );
  });

  testWidgets('LEFT from the channel column jumps to the genre rail', (
    tester,
  ) async {
    await pumpGuide(tester);

    _nodeLabelled(tester, 'GuideChannel:5').requestFocus();
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideFilter:0');
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'the controls row is one horizontal run and descends to the '
      'channel column', (tester) async {
    await pumpGuide(tester);

    _nodeLabelled(tester, 'GuideWindowBar:0').requestFocus();
    await tester.pumpAndSettle();

    // Every button from the window chevrons through to Recordings.
    for (var index = 1; index <= 5; index++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(_focusedLabel(), 'GuideWindowBar:$index');
    }
    // The right-hand end refuses rather than escaping the row.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideWindowBar:5');

    for (var index = 4; index >= 0; index--) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(_focusedLabel(), 'GuideWindowBar:$index');
    }

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideChannel:0');

    await tester.sendKeyEvent(LogicalKeyboardKey.mediaFastForward);
    await _pumpFrames(tester);
    expect(_focusedLabel(), startsWith('GuideChannel:'));
    final pagedRow = int.parse(_focusedLabel()!.split(':').last);
    expect(pagedRow, greaterThan(0));

    await tester.sendKeyEvent(LogicalKeyboardKey.mediaRewind);
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:0');

    final anchorMinutes = await establishAnchor(tester);
    final offsets = _horizontalOffsets(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.mediaFastForward);
    await _pumpFrames(tester);
    expect(_focusedCell()!.row, pagedRow);
    expect(_focusedCell()!.index, _cellIndexForRow(pagedRow, anchorMinutes));
    expect(_horizontalOffsets(tester), offsets);

    await tester.sendKeyEvent(LogicalKeyboardKey.mediaRewind);
    await _pumpFrames(tester);
    expect(_focusedCell()!.row, 0);
    expect(_focusedCell()!.index, _cellIndexForRow(0, anchorMinutes));
    expect(_horizontalOffsets(tester), offsets);
  });

  testWidgets(
    'a paged-ahead guide does not re-anchor at a half-hour boundary',
    (tester) async {
      var now = DateTime(2026, 1, 10, 10, 29, 30);
      _fixtureWindowStart = guideLeftEdge(now);
      await pumpGuide(tester, now: () => now);
      final originalRange = _windowRangeText(tester);

      final next = _nodeLabelled(tester, 'GuideWindowBar:2');
      next.requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      final futureRange = _windowRangeText(tester);
      expect(futureRange, isNot(originalRange));
      expect(_focusedLabel(), 'GuideWindowBar:2');

      now = now.add(const Duration(minutes: 1));
      await tester.pump(const Duration(minutes: 1));
      await _pumpFrames(tester);

      expect(_windowRangeText(tester), futureRange);
      expect(_focusedLabel(), 'GuideWindowBar:2');
    },
  );

  testWidgetsWithLayout(InterfaceLayout.desktop, 'a live window refresh keeps focus in channel search', (
    tester,
  ) async {
    var now = DateTime(2026, 1, 10, 10, 29, 30);
    _fixtureWindowStart = guideLeftEdge(now);
    await pumpGuide(tester, now: () => now);

    _nodeLabelled(tester, 'GuideProgramRow0:0').requestFocus();
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideProgramRow0:0');
    await tester.tap(find.byType(LocalSearchField));
    await tester.pumpAndSettle();
    expect(_nodeLabelled(tester, 'GuideSearch').hasFocus, isTrue);

    final beforeRefresh = _windowRangeText(tester);
    now = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    await _pumpFrames(tester);

    expect(_windowRangeText(tester), isNot(beforeRefresh));
    expect(_nodeLabelled(tester, 'GuideSearch').hasFocus, isTrue);
  });

  for (final (moveToSearch, removeProgram, fails) in [
    (false, false, false),
    (true, false, false),
    (false, true, false),
    (false, false, true),
  ]) {
    testWidgetsWithLayout(
      InterfaceLayout.tv,
      'a live category refresh respects programme focus '
      '(move: $moveToSearch, removed: $removeProgram, fails: $fails)',
      (tester) async {
        if (removeProgram) channelCount = 3;
        var now = DateTime(2026, 1, 10, 10, 59, 30);
        _fixtureWindowStart = guideLeftEdge(now);
        final previousStart = _fixtureWindowStart;
        final start = DateTime(2026, 1, 10, 11);
        final replacement = Completer<void>();
        var refreshStarted = false;
        var failListings = fails;
        when(
          () => liveTvApi.getGuide(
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
        ).thenAnswer((invocation) async {
          if (invocation.namedArguments[#startDate] != previousStart) {
            refreshStarted = true;
            await replacement.future;
            if (failListings) throw StateError('Movies listings unavailable');
          }
          return {
            'Items': [
              if (!removeProgram || !refreshStarted)
                {
                  'Id': 'same-movie',
                  'ChannelId': removeProgram ? 'ch1' : 'ch0',
                  'Name': 'The same movie',
                  'IsMovie': true,
                  'StartDate': start.toIso8601String(),
                  'EndDate': start.add(const Duration(hours: 1)).toIso8601String(),
                },
              if (removeProgram)
                for (final id in ['ch0', 'ch2'])
                  {
                    'Id': 'movie-$id',
                    'ChannelId': id,
                    'Name': 'Movie $id',
                    'IsMovie': true,
                    'StartDate': start.toIso8601String(),
                    'EndDate': start.add(const Duration(hours: 1)).toIso8601String(),
                  },
            ],
          };
        });
        await pumpGuide(
          tester,
          now: () => now,
          initialFilter: (GuideFilter.movies, null),
        );
        final search = tester.widget<LocalSearchField>(find.byType(LocalSearchField));
        search.controller.text = removeProgram ? 'Channel' : 'Channel 0';
        await _pumpFrames(tester);
        final program = find.byWidgetPredicate(
          (widget) => widget is EpgProgramCell && widget.title == 'The same movie',
        );
        FocusNode programNode() => tester
            .widgetList<Focus>(find.ancestor(of: program, matching: find.byType(Focus)))
            .map((focus) => focus.focusNode)
            .whereType<FocusNode>()
            .singleWhere((node) => node.debugLabel?.startsWith('GuideProgramRow') ?? false);
        programNode().requestFocus();
        await tester.pump();
        expect(programNode().hasPrimaryFocus, isTrue);

        now = now.add(const Duration(minutes: 1));
        await tester.pump(const Duration(minutes: 1));
        await _pumpFrames(tester);
        expect(refreshStarted, isTrue);
        expect(program, findsNothing);
        if (moveToSearch) {
          search.focusNode.requestFocus();
          await tester.pump();
          expect(search.focusNode.hasPrimaryFocus, isTrue);
        }
        replacement.complete();
        await _pumpFrames(tester);

        if (fails) {
          expect(program, findsNothing);
          expect(_focusedLabel(), 'GuideErrorRetry');
          failListings = false;
          await tester.sendKeyEvent(LogicalKeyboardKey.select);
          await _pumpFrames(tester);
          expect(program, findsOneWidget);
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await _pumpFrames(tester);
          expect(_focusedLabel(), 'GuideFilter:0');
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await _pumpFrames(tester);
          expect(_focusedLabel(), 'GuideWindowBar:0');
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await _pumpFrames(tester);
          expect(_focusedLabel(), 'GuideChannel:0');
        } else if (removeProgram) {
          expect(program, findsNothing);
          expect(_nodeLabelled(tester, 'GuideChannel:0').hasPrimaryFocus, isTrue);
        } else {
          expect(program, findsOneWidget);
          expect(search.focusNode.hasPrimaryFocus, moveToSearch);
          expect(programNode().hasPrimaryFocus, !moveToSearch);
        }
      },
    );
  }

  testWidgetsWithLayout(
    InterfaceLayout.desktop,
    'an older live refresh cannot move category search focus after Next',
    (tester) async {
      channelCount = 3;
      var now = DateTime(2026, 1, 10, 10, 29, 30);
      _fixtureWindowStart = guideLeftEdge(now);
      final liveStart = guideLeftEdge(now.add(const Duration(minutes: 1)));
      final live = Completer<void>();
      final later = Completer<void>();
      var liveStarted = false;
      var laterStarted = false;
      when(
        () => liveTvApi.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          isSports: true,
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((invocation) async {
        final start = invocation.namedArguments[#startDate] as DateTime;
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        final id = start.isAfter(liveStart) ? 'ch1' : 'ch0';
        if (start == liveStart) {
          liveStarted = true;
          await live.future;
        } else if (start.isAfter(liveStart)) {
          laterStarted = true;
          await later.future;
        }
        return {
          'Items': [
            if (ids.contains(id))
              for (final program in _programsFor(id)) {...program, 'IsSports': true},
          ],
        };
      });
      await pumpGuide(
        tester,
        now: () => now,
        initialFilter: (GuideFilter.sports, null),
      );
      final search = tester.widget<LocalSearchField>(
        find.byType(LocalSearchField),
      );
      search.controller.text = 'Channel';
      await _pumpFrames(tester);
      expect(find.widgetWithText(EpgChannelCell, 'Channel 0'), findsWidgets);
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pump();

      now = now.add(const Duration(minutes: 1));
      await tester.pump(const Duration(minutes: 1));
      await _pumpFrames(tester);
      expect(liveStarted, isTrue);
      final next = _nodeLabelled(tester, 'GuideWindowBar:2');
      await tester.tap(
        find.byWidgetPredicate(
          (widget) => widget is Focus && widget.focusNode == next,
        ),
      );
      await _pumpFrames(tester);
      expect(laterStarted, isTrue);
      later.complete();
      await _pumpFrames(tester);
      expect(find.widgetWithText(EpgChannelCell, 'Channel 0'), findsNothing);
      expect(find.widgetWithText(EpgChannelCell, 'Channel 1'), findsWidgets);
      final retainedFocus = FocusManager.instance.primaryFocus;
      expect(retainedFocus, isA<FocusScopeNode>());
      live.complete();
      await _pumpFrames(tester);
      expect(FocusManager.instance.primaryFocus, same(retainedFocus));
    },
  );

  for (final (moveToSearch, reorder, newResults) in [
    (false, false, null),
    (true, false, null),
    (false, true, null),
    (false, false, const ['ch1']),
    (false, false, const <String>[]),
  ]) {
    testWidgetsWithLayout(
      InterfaceLayout.desktop,
      'live refresh respects category result focus (search: $moveToSearch, reordered: $reorder, new results: $newResults)',
      (tester) async {
        channelCount = 8;
        if (reorder) {
          await GetIt.instance<UserPreferences>().set(
            UserPreferences.liveTvChannelSortBy,
            ChannelSortBy.favoritesFirst,
          );
          addTearDown(userDataSync.reset);
        }
        var now = DateTime(2026, 1, 10, 10, 29, 30);
        _fixtureWindowStart = guideLeftEdge(now);
        final previousStart = _fixtureWindowStart;
        final replacement = Completer<void>();
        var refreshStarted = false;
        when(
          () => liveTvApi.getGuide(
            startDate: any(named: 'startDate'),
            endDate: any(named: 'endDate'),
            channelIds: any(named: 'channelIds'),
            isSports: true,
            fields: any(named: 'fields'),
            enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
            enableImages: any(named: 'enableImages'),
            enableUserData: any(named: 'enableUserData'),
            userId: any(named: 'userId'),
          ),
        ).thenAnswer((invocation) async {
          final ids = invocation.namedArguments[#channelIds] as List<String>;
          final refreshing = invocation.namedArguments[#startDate] != previousStart;
          if (refreshing) {
            refreshStarted = true;
            await replacement.future;
          }
          return {
            'Items': [
              for (final id in ids)
                if (!refreshing || (newResults?.contains(id) ?? true))
                  for (final program in _programsFor(id))
                    {...program, 'IsSports': true},
            ],
          };
        });
        await pumpGuide(
          tester,
          now: () => now,
          initialFilter: (GuideFilter.sports, null),
        );
        final search = tester.widget<LocalSearchField>(
          find.byType(LocalSearchField),
        );
        final query = reorder || newResults != null ? 'Channel' : 'Channel 0';
        search.controller.text = query;
        await _pumpFrames(tester);
        expect(find.widgetWithText(EpgChannelCell, 'Channel 0'), findsWidgets);
        _nodeLabelled(tester, 'GuideProgramRow0:0').requestFocus();
        await tester.pump();
        expect(_focusedLabel(), 'GuideProgramRow0:0');
        _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
        await tester.pump();
        expect(_focusedLabel(), 'GuideChannel:0');
        now = now.add(const Duration(minutes: 1));
        if (reorder) userDataSync.publish('ch1', {'IsFavorite': true});
        await tester.pump(const Duration(minutes: 1));
        await _pumpFrames(tester);
        expect(refreshStarted, isTrue);
        if (moveToSearch) {
          search.focusNode.requestFocus();
          await tester.pump();
          expect(search.focusNode.hasPrimaryFocus, isTrue);
        }
        replacement.complete();
        await _pumpFrames(tester);
        expect(search.controller.text, query);
        if (newResults == null) {
          expect(find.widgetWithText(EpgChannelCell, 'Channel 0'), findsWidgets);
        } else {
          expect(find.widgetWithText(EpgChannelCell, 'Channel 0'), findsNothing);
        }
        if (moveToSearch || newResults?.isEmpty == true) {
          expect(search.focusNode.hasPrimaryFocus, isTrue);
        } else if (newResults != null) {
          expect(_focusedLabel(), 'GuideChannel:0');
          expect(
            tester.widgetList<EpgChannelCell>(find.byType(EpgChannelCell))
                .where((cell) => cell.focused).map((cell) => cell.name),
            ['Channel 1'],
          );
        } else {
          expect(_focusedLabel(), reorder ? 'GuideChannel:1' : 'GuideChannel:0');
          expect(
            tester.widgetList<EpgChannelCell>(find.byType(EpgChannelCell))
                .where((cell) => cell.focused).map((cell) => cell.name),
            ['Channel 0'],
          );
        }
      },
    );
  }

  testWidgetsWithLayout(
    InterfaceLayout.desktop,
    'a Sports search result does not restart its failed browse page',
    (tester) async {
      channelCount = 202;
      final now = DateTime(2026, 1, 10, 10, 30);
      final next = DateTime(2026, 1, 11);
      _fixtureWindowStart = guideLeftEdge(now);
      final dateBrowseReads = <List<String>>[];
      when(
        () => liveTvApi.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          isSports: true,
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((invocation) async {
        final start = invocation.namedArguments[#startDate] as DateTime;
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        if (start.day == next.day && ids.length > 1) {
          dateBrowseReads.add(ids);
          if (dateBrowseReads.length == 1) {
            throw TimeoutException('Sports browse page');
          }
        }
        return {
          'Items': [
            for (final id in ids)
              for (final program in _programsFor(id))
                {...program, 'IsSports': true},
          ],
        };
      });
      await pumpGuide(
        tester,
        now: () => now,
        initialFilter: (GuideFilter.sports, null),
      );
      final search = tester.widget<LocalSearchField>(find.byType(LocalSearchField));
      search.controller.text = 'Channel 200';
      await _pumpFrames(tester);
      expect(find.widgetWithText(EpgChannelCell, 'Channel 200'), findsWidgets);

      await tester.tap(find.byIcon(Icons.calendar_today));
      await tester.pumpAndSettle();
      _fixtureWindowStart = DateTime(next.year, next.month, next.day, now.hour);
      Navigator.of(tester.element(find.byType(DatePickerDialog))).pop(next);
      await _pumpFrames(tester);

      expect(find.widgetWithText(EpgChannelCell, 'Channel 200'), findsWidgets);
      expect(dateBrowseReads, hasLength(1));

      search.controller.clear();
      await _pumpFrames(tester);
      expect(dateBrowseReads.skip(1).expand((ids) => ids), contains('ch0'));
    },
  );

  for (final changeDate in [false, true]) {
    testWidgetsWithLayout(
      InterfaceLayout.desktop,
      'a window reload leaves focus in Search (date picker: $changeDate)',
      (tester) async {
        final now = DateTime(2026, 1, 10, 10, 30);
        final next = DateTime(2026, 1, 11);
        _fixtureWindowStart = guideLeftEdge(now);
        final datePage = Completer<void>();
        var holdReload = false;
        var dateLoadStarted = false;
        when(
          () => liveTvApi.getGuide(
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
          final start = invocation.namedArguments[#startDate] as DateTime;
          final ids = invocation.namedArguments[#channelIds] as List<String>;
          if (holdReload && (!changeDate || start.day == next.day)) {
            dateLoadStarted = true;
            await datePage.future;
          }
          return {
            'Items': [for (final id in ids) ..._programsFor(id)],
          };
        });
        await pumpGuide(tester, now: () => now);
        _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(_focusedCell()?.row, 0);

        holdReload = true;
        if (changeDate) {
          await tester.tap(find.byIcon(Icons.calendar_today));
          await tester.pumpAndSettle();
          Navigator.of(tester.element(find.byType(DatePickerDialog))).pop(next);
        } else {
          await tester.tap(find.text('Now'));
        }
        await _pumpFrames(tester);
        expect(dateLoadStarted, isTrue);
        final search = tester.widget<LocalSearchField>(
          find.byType(LocalSearchField),
        );
        search.focusNode.requestFocus();
        await tester.pump();
        expect(search.focusNode.hasPrimaryFocus, isTrue);

        if (changeDate) {
          _fixtureWindowStart = DateTime(next.year, next.month, next.day, 10);
        }
        datePage.complete();
        await _pumpFrames(tester);
        expect(search.focusNode.hasPrimaryFocus, isTrue);
      },
    );
  }

  final playingMatchesCategory = ValueVariant<bool>({false, true});
  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'selecting an in-player category checks the off-page playing station',
    (tester) async {
      channelCount = 251;
      final matches = playingMatchesCategory.currentValue!;
      final playingReads = <List<String>>[];
      final laterPage = Completer<void>();
      when(
        () => liveTvApi.getGuide(
          startDate: any(named: 'startDate'),
          endDate: any(named: 'endDate'),
          channelIds: any(named: 'channelIds'),
          isSports: true,
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          enableImages: any(named: 'enableImages'),
          enableUserData: any(named: 'enableUserData'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer((invocation) async {
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        if (ids.contains('ch250')) {
          if (ids.length == 1) {
            playingReads.add(ids);
          } else {
            await laterPage.future;
          }
        }
        return {
          'Items': [
            for (final id in ids)
              if (id != 'ch250' || matches)
                for (final program in _programsFor(id))
                  {...program, 'IsSports': true},
          ],
        };
      });
      await pumpGuide(
        tester,
        miniPlayerMode: true,
        currentChannel: GuideChannel.fromRawItem(_channelRaw(250)),
      );

      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      final picker = find.byType(GuideFilterPicker);
      final vm = tester.widget<GuideFilterPicker>(picker).vm;
      const sports = (GuideFilter.sports, null);
      await tester.tap(find.byKey(const ValueKey<GuideFilterChoice>(sports)));
      await _pumpFrames(tester);

      try {
        expect(vm.filterChoice, sports);
        expect(vm.state, GuideState.ready);
        expect(playingReads, [['ch250']]);
        expect(vm.surfingChannels.any((station) => station.id == 'ch250'), matches);
      } finally {
        laterPage.complete();
        await _pumpFrames(tester);
      }
    },
    variant: playingMatchesCategory,
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'in-player Movies Back recovery keeps the off-page playing station',
    (tester) async {
      channelCount = 250;
      final now = DateTime(2026, 1, 10, 10, 15);
      final live = guideLeftEdge(now);
      final targetWindows = <DateTime>[];
      var failedLiveRead = false;
      var failLiveRead = false;
      when(() => liveTvApi.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: any(named: 'channelIds'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        userId: any(named: 'userId'),
      )).thenAnswer((invocation) async {
        if (failLiveRead && invocation.namedArguments[#startDate] == live) {
          failedLiveRead = true;
          throw const FormatException('live listings unavailable');
        }
        return {'Items': <dynamic>[]};
      });
      when(() => liveTvApi.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: any(named: 'channelIds'),
        isMovie: true,
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        userId: any(named: 'userId'),
      )).thenAnswer((invocation) async {
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        final start = invocation.namedArguments[#startDate] as DateTime;
        if (ids.length == 1 && ids.single == 'ch220') targetWindows.add(start);
        return {
          'Items': [
            for (final id in ids)
              {
                'Id': 'movie-$id',
                'ChannelId': id,
                'Name': 'Movie $id',
                'StartDate': start.toIso8601String(),
                'EndDate': start.add(const Duration(hours: 2)).toIso8601String(),
                'IsMovie': true,
              },
          ],
        };
      });
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvLastChannelId,
        'ch220',
      );
      final back = LiveTvGuideBackController();
      await pumpGuide(
        tester,
        miniPlayerMode: true,
        now: () => now,
        initialFilter: (GuideFilter.movies, null),
        currentChannel: const GuideChannel(
          id: 'ch220',
          name: 'Channel 220',
          rawData: {},
        ),
        backController: back,
      );
      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      final picker = find.byType(GuideFilterPicker);
      final vm = tester.widget<GuideFilterPicker>(picker).vm;
      Navigator.of(tester.element(picker)).pop();
      await _pumpFrames(tester);
      expect(targetWindows, [live]);
      vm.setFilter(GuideFilter.all);
      await _pumpFrames(tester);
      expect(vm.hasUnfilteredListingsFor('ch0'), isTrue);
      vm.setFilter(GuideFilter.movies);
      await vm.setWindowStart(live.add(const Duration(hours: 1)));
      await _pumpFrames(tester);
      expect(vm.surfingChannels.any((channel) => channel.id == 'ch220'), isTrue);

      final row = tester.widgetList<Focus>(find.byType(Focus))
          .map((widget) => widget.focusNode)
          .whereType<FocusNode>()
          .firstWhere((node) => node.debugLabel?.startsWith('GuideChannel:') ?? false);
      row.requestFocus();
      await tester.pump();
      expect(row.hasPrimaryFocus, isTrue);
      failLiveRead = true;
      expect(back.consumeBackPress(), isTrue);
      await _pumpFrames(tester);

      expect(failedLiveRead, isTrue);
      expect(targetWindows, [live, live]);
      expect(vm.surfingChannels.any((channel) => channel.id == 'ch220'), isTrue);
    },
  );

  testWidgetsWithLayout(InterfaceLayout.tv, 'a stale in-player Movies resume reloads the playing station', (
    tester,
  ) async {
    channelCount = 250;
    var now = DateTime(2026, 1, 10, 10);
    final targetWindows = <DateTime>[];
    when(() => liveTvApi.getGuide(
      startDate: any(named: 'startDate'),
      endDate: any(named: 'endDate'),
      channelIds: any(named: 'channelIds'),
      isMovie: true,
      fields: any(named: 'fields'),
      enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
      enableImages: any(named: 'enableImages'),
      enableUserData: any(named: 'enableUserData'),
      userId: any(named: 'userId'),
    )).thenAnswer((invocation) async {
      final ids = invocation.namedArguments[#channelIds] as List<String>;
      final start = invocation.namedArguments[#startDate] as DateTime;
      if (ids.length == 1 && ids.single == 'ch220') targetWindows.add(start);
      return {
        'Items': [
          for (final id in ids)
            {
              'Id': 'movie-$id',
              'ChannelId': id,
              'Name': 'Movie $id',
              'StartDate': start.toIso8601String(),
              'EndDate': start.add(const Duration(hours: 2)).toIso8601String(),
              'IsMovie': true,
            },
        ],
      };
    });
    await pumpGuide(
      tester,
      miniPlayerMode: true,
      now: () => now,
      initialFilter: (GuideFilter.movies, null),
      currentChannel: const GuideChannel(id: 'ch220', name: 'Channel 220', rawData: {}),
    );
    expect(targetWindows, [guideLeftEdge(now)]);

    now = now.add(const Duration(hours: 1));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _pumpFrames(tester);

    expect(targetWindows.last, guideLeftEdge(now));
  });

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'the mini player follows the visible Sports schedule after the host programme ends',
    (tester) async {
      var now = DateTime(2026, 1, 10, 10, 21, 45);
      final switchover = now.add(const Duration(seconds: 15));
      final previous = GuideProgram(
        id: 'previous',
        channelId: 'ch0',
        name: 'Pre-game show',
        startDate: now.subtract(const Duration(minutes: 15)),
        endDate: switchover,
        rawData: const {},
      );
      when(() => liveTvApi.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: any(named: 'channelIds'),
        isSports: true,
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        userId: any(named: 'userId'),
      )).thenAnswer((_) async => {
        'Items': [
          {
            'Id': 'match',
            'ChannelId': 'ch0',
            'Name': 'Live match',
            'StartDate': switchover.toIso8601String(),
            'EndDate': switchover.add(const Duration(hours: 1)).toIso8601String(),
            'IsSports': true,
          },
        ],
      });
      await pumpGuide(
        tester,
        miniPlayerMode: true,
        now: () => now,
        initialFilter: (GuideFilter.sports, null),
        currentChannel: GuideChannel.fromRawItem(_channelRaw(0)),
        currentProgram: previous,
      );

      final preview = find.byType(LiveTvMiniPlayer);
      expect(find.widgetWithText(EpgProgramCell, 'Live match'), findsWidgets);
      expect(tester.widget<LiveTvMiniPlayer>(preview).programTitle, 'Pre-game show');

      now = switchover;
      await tester.pump(const Duration(seconds: 15));

      expect(tester.widget<LiveTvMiniPlayer>(preview).programTitle, 'Live match');
    },
  );

  final moveDuringPaging = ValueVariant<String>({
    'stay',
    'move',
    'no matches',
    'selected station removed',
  });
  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'a searched programme page restores focus only when the viewer stays',
    (tester) async {
      final now = DateTime(2026, 1, 10, 10, 15);
      _fixtureWindowStart = guideLeftEdge(now);
      final scenario = moveDuringPaging.currentValue!;
      final stationRemoved = scenario == 'selected station removed';
      channelCount = stationRemoved ? 3 : 1;
      final page = Completer<void>();
      var pageStarted = false;
      when(
        () => liveTvApi.getGuide(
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
      ).thenAnswer((invocation) async {
        final start = invocation.namedArguments[#startDate] as DateTime;
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        final shifted = start.isAfter(_fixtureWindowStart);
        if (shifted) {
          pageStarted = true;
          await page.future;
          if (scenario == 'no matches') return {'Items': []};
        }
        return {
          'Items': [
            for (final id in ids)
              if (!shifted || !stationRemoved || id != 'ch1')
                for (final program in _programsFor(id))
                  {...program, 'IsMovie': true},
          ],
        };
      });
      await pumpGuide(
        tester,
        now: () => now,
        initialFilter: (GuideFilter.movies, null),
      );
      final range = _windowRangeText(tester);
      final search = tester.widget<LocalSearchField>(find.byType(LocalSearchField));
      search.controller.text = stationRemoved ? 'Channel' : 'Channel 0';
      await _pumpFrames(tester);
      final startRow = stationRemoved ? 1 : 0;
      final programmeNodes = tester
          .widgetList<Focus>(find.byType(Focus))
          .map((focus) => focus.focusNode)
          .whereType<FocusNode>()
          .where((node) => node.debugLabel?.startsWith('GuideProgramRow$startRow:') ?? false);
      final lastProgramme = programmeNodes.last;
      lastProgramme.requestFocus();
      await _pumpFrames(tester);
      expect(lastProgramme.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await _pumpFrames(tester);
      expect(pageStarted, isTrue);
      expect(find.byType(EpgProgramCell), findsNothing);
      if (scenario == 'move') {
        search.focusNode.requestFocus();
        await tester.pump();
      }
      page.complete();
      await _pumpFrames(tester);

      expect(_windowRangeText(tester), isNot(range));
      if (stationRemoved) {
        expect(find.widgetWithText(EpgChannelCell, 'Channel 1'), findsNothing);
        expect(_focusedLabel(), 'GuideChannel:0');
      } else {
        expect(
          _focusedLabel(),
          startsWith(scenario == 'stay' ? 'GuideProgramRow0:' : 'GuideSearch'),
        );
      }
    },
    variant: moveDuringPaging,
  );

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'a searched timeline keeps the selected station when its page arrives last',
    (tester) async {
      final now = DateTime(2026, 1, 10, 10, 15);
      _fixtureWindowStart = guideLeftEdge(now);
      channelCount = 251;
      final page = Completer<void>();
      var laterPageStarted = false;
      when(
        () => liveTvApi.getGuide(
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
      ).thenAnswer((invocation) async {
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        final start = invocation.namedArguments[#startDate] as DateTime;
        final shifted = start.isAfter(_fixtureWindowStart);
        if (shifted && ids.contains('ch250')) {
          laterPageStarted = true;
          await page.future;
        }
        return {
          'Items': [
            for (final id in ids)
              if (id == 'ch250' || (shifted && id == 'ch0'))
                for (final program in _programsFor(id))
                  {...program, 'IsMovie': true},
          ],
        };
      });
      await pumpGuide(tester, now: () => now, initialFilter: (GuideFilter.movies, null));
      final search = tester.widget<LocalSearchField>(find.byType(LocalSearchField));
      search.controller.text = 'Channel';
      await _pumpFrames(tester);
      expect(find.widgetWithText(EpgChannelCell, 'Channel 250'), findsWidgets);
      final lastProgramme = tester
          .widgetList<Focus>(find.byType(Focus))
          .map((focus) => focus.focusNode)
          .whereType<FocusNode>()
          .lastWhere((node) => node.debugLabel?.startsWith('GuideProgramRow0:') ?? false);
      lastProgramme.requestFocus();
      await _pumpFrames(tester);
      expect(lastProgramme.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await _pumpFrames(tester);
      expect(laterPageStarted, isTrue);
      page.complete();
      await _pumpFrames(tester);

      expect(find.widgetWithText(EpgChannelCell, 'Channel 0'), findsWidgets);
      expect(find.widgetWithText(EpgChannelCell, 'Channel 250'), findsWidgets);
      expect(_focusedLabel(), startsWith('GuideProgramRow1:'));
    },
  );

  testWidgetsWithLayout(
    InterfaceLayout.desktop,
    'Down resumes category pages after closing Browse in Now/Next',
    (tester) async {
      channelCount = 251;
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.epgMobileView,
        EpgMobileView.list,
      );
      when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
        (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
      );
      var laterPageStarted = false;
      when(
        () => liveTvApi.getGuide(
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
      ).thenAnswer((invocation) async {
        final ids = invocation.namedArguments[#channelIds] as List<String>;
        if (ids.contains('ch250')) laterPageStarted = true;
        return {
          'Items': [
            for (final id in ids.take(24))
              for (final program in _programsFor(id)) {...program, 'IsMovie': true},
          ],
        };
      });
      await pumpGuide(tester, initialFilter: (GuideFilter.movies, null));
      tester.view.physicalSize = const Size(580, 720);
      await _pumpFrames(tester);
      expect(find.byType(EpgNowNextCard), findsWidgets);

      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pump();
      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      Navigator.of(tester.element(find.byType(GuideFilterPicker))).pop();
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideChannel:0');
      expect(laterPageStarted, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      expect(_focusedLabel(), 'GuideChannel:1');
      expect(laterPageStarted, isTrue);
    },
  );

  testWidgetsWithLayout(InterfaceLayout.desktop, 'a live window refresh keeps focus on Browse', (tester) async {
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
    );
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.both,
    );
    var now = DateTime(2026, 1, 10, 10, 29, 30);
    _fixtureWindowStart = guideLeftEdge(now);
    await pumpGuide(tester, now: () => now);

    _nodeLabelled(tester, 'GuideProgramRow0:0').requestFocus();
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideProgramRow0:0');
    _nodeLabelled(tester, 'GuideBrowse').requestFocus();
    await tester.pump();
    expect(_focusedLabel(), 'GuideBrowse');

    final beforeRefresh = _windowRangeText(tester);
    now = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    await _pumpFrames(tester);

    expect(_windowRangeText(tester), isNot(beforeRefresh));
    expect(_focusedLabel(), 'GuideBrowse');
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'a search that keeps every row keeps the focused preview', (
    tester,
  ) async {
    await pumpGuide(tester);

    final search = tester.widget<LocalSearchField>(find.byType(LocalSearchField));
    search.controller.text = 'Channel';
    _nodeLabelled(tester, 'GuideChannel:3').requestFocus();
    await tester.pump();
    expect(
      tester.widget<EpgHeroPreview>(find.byType(EpgHeroPreview)).title,
      'Channel 3',
    );

    await tester.pump(const Duration(milliseconds: 200));
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideChannel:3');
    expect(
      tester.widget<EpgHeroPreview>(find.byType(EpgHeroPreview)).title,
      'Channel 3',
    );
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'activating a TV filter shortcut keeps focus in the strip', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.both,
    );
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
    );
    await pumpGuide(tester);
    _nodeLabelled(tester, 'GuideBrowse').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(_focusedLabel(), 'GuideShortcut:category:favorites');

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideShortcut:category:favorites');
    expect(
      find.descendant(
        of: find.byTooltip('Filters'),
        matching: find.text('Favorites'),
      ),
      findsOneWidget,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideShortcut:category:movies');
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'a live window refresh keeps focus on a filter shortcut', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvCategoryDisplay,
      LiveTvCategoryDisplay.both,
    );
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
    );
    var now = DateTime(2026, 1, 10, 10, 29, 30);
    _fixtureWindowStart = guideLeftEdge(now);
    await pumpGuide(tester, now: () => now);

    _nodeLabelled(tester, 'GuideProgramRow0:0').requestFocus();
    await tester.pumpAndSettle();
    _nodeLabelled(tester, 'GuideBrowse').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(_focusedLabel(), 'GuideShortcut:category:favorites');

    final beforeRefresh = _windowRangeText(tester);
    now = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    await _pumpFrames(tester);

    expect(_windowRangeText(tester), isNot(beforeRefresh));
    expect(_focusedLabel(), 'GuideShortcut:category:favorites');
  });

  testWidgetsWithLayout(
    InterfaceLayout.tv,
    'a covered filter rail reveals the selected chip after removing the focused chip',
    (tester) async {
      final nodes = [
        for (var i = 0; i < 9; i++) FocusNode(debugLabel: 'Filter test $i'),
      ];
      final count = ValueNotifier(nodes.length);
      addTearDown(count.dispose);
      addTearDown(() {
        for (final node in nodes) {
          node.dispose();
        }
      });
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: nav,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: ValueListenableBuilder<int>(
              valueListenable: count,
              builder: (_, value, _) => EpgFilterRail(
                labels: [for (var i = 0; i < value; i++) 'Filter group $i'],
                selectedIndex: 0,
                onSelect: (_) {},
                apple: false,
                focusNodeFor: (index) => nodes[index],
              ),
            ),
          ),
        ),
      ));
      nodes.last.requestFocus();
      await tester.pumpAndSettle();
      final rail = find.byType(EpgFilterRail, skipOffstage: false);
      final scroller = tester.state<ScrollableState>(
        find.descendant(
          of: rail,
          matching: find.byType(Scrollable, skipOffstage: false),
          skipOffstage: false,
        ),
      );
      expect(scroller.position.pixels, greaterThan(320));

      unawaited(nav.currentState!.push<void>(
        PageRouteBuilder(
          opaque: false,
          requestFocus: false,
          pageBuilder: (_, _, _) => const Center(child: Text('Front route')),
        ),
      ));
      await tester.pumpAndSettle();
      expect(nodes.last.hasPrimaryFocus, isTrue);
      count.value--;
      await tester.pumpAndSettle();

      expect(scroller.position.pixels, 0);
      expect(nodes.first.hasPrimaryFocus, isFalse);
    },
  );

  testWidgetsWithLayout(InterfaceLayout.tv, 'the compact TV filter rail and channel search share focus', (
    tester,
  ) async {
    await pumpGuide(tester);
    tester.view.physicalSize = const Size(960, 540);
    await _pumpFrames(tester);

    final rail = tester.widget<EpgFilterRail>(find.byType(EpgFilterRail));
    rail.focusNodeFor(rail.labels.length - 1).requestFocus();
    await _pumpFrames(tester);
    expect(rail.focusNodeFor(rail.labels.length - 1).hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideSearch');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await _pumpFrames(tester);
    expect(_focusedLabel(), 'GuideFilter:0');
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'deferred timeline entry keeps the past window end as its anchor', (
    tester,
  ) async {
    final now = DateTime(2026, 1, 10, 10, 15);
    _fixtureWindowStart = guideLeftEdge(now).subtract(const Duration(hours: 4));
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvChannelSortBy,
      ChannelSortBy.favoritesFirst,
    );
    addTearDown(userDataSync.reset);
    await pumpGuide(tester, now: () => now);

    _nodeLabelled(tester, 'GuideWindowBar:0').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _pumpFrames(tester);
    _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
    await tester.pump();

    userDataSync.publish('ch1', {'IsFavorite': true});
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await _pumpFrames(tester);
    expect(_focusedCell()?.row, 1);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    expect(_focusedCell()?.row, 2);
    expect(
      tester.widget<EpgHeroPreview>(find.byType(EpgHeroPreview)).programTitle,
      'ch2 show 225',
    );
  });

  testWidgets('holding DOWN steps rows, then pages at a steady pace', (
    tester,
  ) async {
    await pumpGuide(tester);
    await establishAnchor(tester);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 180));
    }
    expect(_focusedCell()!.row, 4, reason: 'the first repeats move a row each');

    await tester.pump(const Duration(seconds: 1));
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 16));
    // Comes right behind a page, so it moves nothing.
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    final page = _focusedCell()!.row - 4;
    expect(page, greaterThan(1));

    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    expect(_focusedCell()!.row, 4 + 2 * page);

    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
  });

  testWidgets('holding DOWN pages the channel column too', (tester) async {
    await pumpGuide(tester);
    _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump(const Duration(milliseconds: 1600));
    expect(_focusedLabel(), 'GuideChannel:1');

    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    final label = _focusedLabel()!;
    expect(label, startsWith('GuideChannel:'));
    expect(int.parse(label.split(':').last), greaterThan(2));

    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
  });

  testWidgets('the channel column handles ordinary vertical arrows', (
    tester,
  ) async {
    await pumpGuide(tester);

    final first = _nodeLabelled(tester, 'GuideChannel:0');
    first.requestFocus();
    await tester.pumpAndSettle();

    final downResult = first.onKeyEvent!(
      first,
      const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.arrowDown,
        logicalKey: LogicalKeyboardKey.arrowDown,
        timeStamp: Duration.zero,
      ),
    );
    await tester.pumpAndSettle();

    expect(downResult, KeyEventResult.handled);
    expect(_focusedLabel(), 'GuideChannel:1');

    final second = _nodeLabelled(tester, 'GuideChannel:1');
    final upResult = second.onKeyEvent!(
      second,
      const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.arrowUp,
        logicalKey: LogicalKeyboardKey.arrowUp,
        timeStamp: Duration.zero,
      ),
    );
    await tester.pumpAndSettle();

    expect(upResult, KeyEventResult.handled);
    expect(_focusedLabel(), 'GuideChannel:0');
  });

  testWidgets('RIGHT enters the program row and LEFT returns to its channel', (
    tester,
  ) async {
    await pumpGuide(tester);

    final channel = _nodeLabelled(tester, 'GuideChannel:1');
    channel.requestFocus();
    await tester.pumpAndSettle();

    final rightResult = channel.onKeyEvent!(
      channel,
      const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.arrowRight,
        logicalKey: LogicalKeyboardKey.arrowRight,
        timeStamp: Duration.zero,
      ),
    );
    await tester.pumpAndSettle();

    expect(rightResult, KeyEventResult.handled);
    expect(_focusedLabel(), startsWith('GuideProgramRow1:'));

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideChannel:1');
  });

  testWidgets(
    'the mini-player guide fetches no program artwork, having no hero band',
    (tester) async {
      when(() => liveTvApi.getProgram(any(), userId: any(named: 'userId')))
          .thenAnswer(
            (inv) async => <String, dynamic>{
              'Id': inv.positionalArguments[0],
              'ChannelId': 'ch0',
              'Name': 'anything',
              'StartDate': _fixtureNow.toUtc().toIso8601String(),
              'EndDate': _fixtureNow
                  .toUtc()
                  .add(const Duration(minutes: 30))
                  .toIso8601String(),
              'ImageTags': <String, dynamic>{'Primary': 'tag'},
            },
          );

      await pumpGuide(tester, miniPlayerMode: true);
      // Past both the scroll debounce and the on-focus artwork debounce.
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();

      verifyNever(
        () => liveTvApi.getProgram(any(), userId: any(named: 'userId')),
      );
    },
  );

  testWidgets('UP from row zero reaches the mini player in miniPlayerMode', (
    tester,
  ) async {
    await pumpGuide(tester, miniPlayerMode: true);

    _nodeLabelled(tester, 'GuideProgramRow0:0').requestFocus();
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();

    expect(_focusedLabel(), 'GuideMiniPlayer');
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'DOWN from the mini player reaches guide Retry', (
    tester,
  ) async {
    when(
      () => liveTvApi.getChannels(
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
      ),
    ).thenThrow(TimeoutException('channel lineup'));
    await pumpGuide(tester, miniPlayerMode: true);

    _nodeLabelled(tester, 'GuideMiniPlayer').requestFocus();
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideMiniPlayer');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();

    expect(_focusedLabel(), 'GuideErrorRetry');
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'an open picker translates its filter labels when locale changes', (
    tester,
  ) async {
    tester.platformDispatcher.localesTestValue = const [Locale('en')];
    addTearDown(tester.platformDispatcher.clearLocalesTestValue);
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({'ch0': {'Local'}}),
    );
    await pumpGuide(tester);
    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    final picker = find.byType(GuideFilterPicker);
    Finder label(String text) => find.descendant(of: picker, matching: find.text(text));
    expect(label('Favorites'), findsOneWidget);

    tester.platformDispatcher.localesTestValue = const [Locale('fr')];
    await tester.pumpAndSettle();

    expect(picker, findsOneWidget);
    expect(label('Favoris'), findsOneWidget);
  });

  testWidgetsWithLayout(InterfaceLayout.tv, 'an embedded guide takes remote input after Retry', (
    tester,
  ) async {
    await pumpGuide(tester, miniPlayerMode: true);
    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    final picker = find.byType(GuideFilterPicker);
    final vm = tester.widget<GuideFilterPicker>(picker).vm;
    Navigator.of(tester.element(picker)).pop();
    await tester.pumpAndSettle();
    final recovered = Completer<Map<String, dynamic>>();
    var failed = false;
    when(
      () => liveTvApi.getGuide(
        startDate: any(named: 'startDate'),
        endDate: any(named: 'endDate'),
        channelIds: any(named: 'channelIds'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        enableImages: any(named: 'enableImages'),
        enableUserData: any(named: 'enableUserData'),
        userId: any(named: 'userId'),
      ),
    ).thenAnswer((_) async {
      if (!failed) {
        failed = true;
        throw TimeoutException('guide listings');
      }
      return recovered.future;
    });
    await vm.setDate(vm.guideDate.add(const Duration(days: 1)));
    await tester.pumpAndSettle();
    _nodeLabelled(tester, 'GuideErrorRetry').requestFocus();
    await tester.pump();
    expect(_focusedLabel(), 'GuideErrorRetry');

    final l10n = AppLocalizations.of(tester.element(find.byType(LiveTvGuideScreen)));
    await tester.tap(find.text(l10n.retry));
    await _pumpFrames(tester);
    _fixtureWindowStart = vm.windowStart;
    recovered.complete({'Items': _programsFor('ch0')});
    await tester.pumpAndSettle();
    expect(vm.state, GuideState.ready);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is EpgProgramCell && widget.title == 'ch0 show 0',
      ),
      findsOneWidget,
    );
    expect(_focusedLabel(), 'GuideBrowse');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await _pumpFrames(tester);
    expect(_focusedLabel(), startsWith('GuideChannel:'));
  });

  testWidgets('TV back returns to the tuned channel, then header, then exits', (
    tester,
  ) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    addTearDown(
      () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
    );
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.liveTvLastChannelId,
      'ch3',
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => LiveTvGuideScreen(now: () => _fixtureNow),
              ),
            ),
            child: const Text('open guide'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open guide'));
    await tester.pumpAndSettle();
    _nodeLabelled(tester, 'GuideChannel:4').requestFocus();
    await tester.pumpAndSettle();
    clearInteractions(liveTvApi);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideChannel:3');
    // Already live, so returning to the channel reloads nothing.
    verifyNever(
      () => liveTvApi.getChannels(
        startIndex: any(named: 'startIndex'),
        limit: any(named: 'limit'),
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
      ),
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideFilter:0');

    // Down from the filters goes through the header, then returns to the
    // channel row where Back left the grid, not the first channel.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideWindowBar:0');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideChannel:3');

    // Re-entering the rows starts the same sequence again.
    _nodeLabelled(tester, 'GuideChannel:4').requestFocus();
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideChannel:3');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_focusedLabel(), 'GuideFilter:0');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(LiveTvGuideScreen), findsNothing);
  });

  testWidgets(
    'a back press is not consumed when the entry channel is filtered out',
    (tester) async {
      // ch5 is the only favorite; the entry channel (ch0, the default when no
      // last-channel preference is set) is not, so switching to the
      // favorites filter drops the entry channel from filteredChannels.
      final favoriteChannel = _channelRaw(5)
        ..['UserData'] = <String, dynamic>{'IsFavorite': true};
      when(
        () => liveTvApi.getChannels(
          startIndex: any(named: 'startIndex'),
          limit: any(named: 'limit'),
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer(
        (_) async => <String, dynamic>{
          'Items': [
            for (var i = 0; i < channelCount; i++)
              if (i == 5) favoriteChannel else _channelRaw(i),
          ],
        },
      );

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
                  builder: (_) => LiveTvGuideScreen(now: () => _fixtureNow),
                ),
              ),
              child: const Text('open guide'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open guide'));
      await tester.pumpAndSettle();
      expect(find.byType(LiveTvGuideScreen), findsOneWidget);

      // Switch to the favorites filter, which excludes the entry channel.
      final filterRail = tester.widget<EpgFilterRail>(
        find.byType(EpgFilterRail),
      );
      filterRail.onSelect(GuideFilter.values.indexOf(GuideFilter.favorites));
      await tester.pumpAndSettle();

      // Move real focus onto the one remaining (favorited) channel row, so
      // the guide's tracked focused channel differs from the entry channel.
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pumpAndSettle();

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      // Back was NOT consumed by the guide's reset-to-entry handling, so the
      // route popped back to the host screen instead of getting stuck.
      expect(find.byType(LiveTvGuideScreen), findsNothing);
    },
  );

  testWidgets(
    'a lineup change while covered by another route does not steal focus',
    (tester) async {
      // ch5 is the only favorite, so switching to the favorites filter later
      // drops every other channel (including the one holding the current
      // selection) from filteredChannels.
      final favoriteChannel = _channelRaw(5)
        ..['UserData'] = <String, dynamic>{'IsFavorite': true};
      when(
        () => liveTvApi.getChannels(
          startIndex: any(named: 'startIndex'),
          limit: any(named: 'limit'),
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer(
        (_) async => <String, dynamic>{
          'Items': [
            for (var i = 0; i < channelCount; i++)
              if (i == 5) favoriteChannel else _channelRaw(i),
          ],
        },
      );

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
                  builder: (_) => LiveTvGuideScreen(now: () => _fixtureNow),
                ),
              ),
              child: const Text('open guide'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open guide'));
      await tester.pumpAndSettle();
      expect(find.byType(LiveTvGuideScreen), findsOneWidget);

      // Establish a selection in the grid before the guide is covered.
      await establishAnchor(tester);

      // A fully opaque covering route wraps the guide in an Offstage, which
      // finders skip by default, so grab the filter callback while the guide
      // is still on top.
      final onSelectFavorites = tester
          .widget<EpgFilterRail>(find.byType(EpgFilterRail))
          .onSelect;

      // Simulate tuning a channel: push a route on top of the guide (the
      // guide stays mounted underneath, exactly like the player) and move
      // focus into it, as the real player does on entry.
      final playerFocusNode = FocusNode(debugLabel: 'FakePlayer');
      addTearDown(playerFocusNode.dispose);
      final guideContext = tester.element(find.byType(LiveTvGuideScreen));
      Navigator.of(guideContext).push(
        MaterialPageRoute<void>(
          builder: (_) => Focus(
            focusNode: playerFocusNode,
            autofocus: true,
            child: const SizedBox(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(_focusedLabel(), 'FakePlayer');

      // Switch to the favorites filter, which changes filteredChannels while
      // the guide is covered by the pushed route.
      onSelectFavorites(GuideFilter.values.indexOf(GuideFilter.favorites));
      await tester.pumpAndSettle();

      // Focus must still belong to the pushed route, not to a guide cell it
      // cannot see.
      expect(
        _focusedLabel(),
        'FakePlayer',
        reason:
            'the covered guide stole focus after a lineup change instead '
            'of leaving it with the route on top',
      );
    },
  );

  for (final editsSearch in [false, true]) {
    testWidgets('playback return preserves focus in Search (edited: $editsSearch)', (tester) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      var now = DateTime(2026, 1, 10, 10, 15);
      _fixtureWindowStart = guideLeftEdge(now);
      final router = GoRouter(routes: [
        GoRoute(path: '/', builder: (_, _) => LiveTvGuideScreen(now: () => now)),
        GoRoute(
          path: Destinations.liveTvPlayer,
          builder: (_, _) => const Scaffold(body: Text('Player')),
        ),
      ]);
      addTearDown(router.dispose);
      await tester.pumpWidget(MaterialApp.router(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        routerConfig: router,
      ));
      await tester.pumpAndSettle();
      final search = tester.widget<LocalSearchField>(find.byType(LocalSearchField));
      if (!editsSearch) {
        search.controller.text = 'Channel';
        await _pumpFrames(tester);
      }
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Player'), findsOneWidget);

      now = now.add(const Duration(hours: 2));
      _fixtureWindowStart = guideLeftEdge(now);
      deferredChannelId = 'ch0';
      router.pop();
      await _pumpFrames(tester);
      expect(releaseDeferredGuide, isNotEmpty);
      search.focusNode.requestFocus();
      if (editsSearch) search.controller.text = 'Channel 1';
      await _pumpFrames(tester);
      deferredChannelId = null;
      for (final release in releaseDeferredGuide.toList()) {
        release();
      }
      await _pumpFrames(tester);

      expect(search.controller.text, editsSearch ? 'Channel 1' : 'Channel');
      expect(search.focusNode.hasPrimaryFocus, isTrue);
      if (editsSearch) expect(find.text('Channel 0'), findsNothing);
    });
  }

  final groupAtOpen = ValueVariant<bool>({false, true});
  testWidgetsWithLayout(InterfaceLayout.desktop, 'the window bar keeps focus during playback return', (
    tester,
  ) async {
    const local = (GuideFilter.all, 'Local');
    final alreadyGrouped = groupAtOpen.currentValue!;
    when(() => liveTvApi.getChannelGroups(userId: 'user')).thenAnswer(
      (_) async => const ChannelGroupLineup({
        'ch0': {'Local'},
        'ch1': {'Local'},
      }),
    );
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var now = DateTime(2026, 1, 10, 10, 15);
    _fixtureWindowStart = guideLeftEdge(now);
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => LiveTvGuideScreen(
        now: () => now,
        initialFilter: alreadyGrouped ? local : (GuideFilter.all, null),
      )),
      GoRoute(
        path: Destinations.liveTvPlayer,
        builder: (_, _) => const Scaffold(body: Text('Player')),
      ),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      routerConfig: router,
    ));
    await _pumpFrames(tester);
    _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Player'), findsOneWidget);

    now = now.add(const Duration(hours: 2));
    _fixtureWindowStart = guideLeftEdge(now);
    deferredChannelId = 'ch0';
    router.pop();
    await _pumpFrames(tester);
    expect(releaseDeferredGuide, isNotEmpty);
    if (!alreadyGrouped) {
      await tester.tap(find.byTooltip('Filters'));
      await _pumpFrames(tester);
      await tester.tap(find.byKey(const ValueKey<GuideFilterChoice>(local)));
      await _pumpFrames(tester);
    }
    _nodeLabelled(tester, 'GuideWindowBar:0').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(_focusedLabel(), 'GuideWindowBar:1');

    deferredChannelId = null;
    for (final release in releaseDeferredGuide.toList()) {
      release();
    }
    await _pumpFrames(tester);
    expect(find.text('Local'), findsOneWidget);
    expect(_focusedLabel(), 'GuideWindowBar:1');
  }, variant: groupAtOpen);
  Future<void> checkSearchedReturn(
    WidgetTester tester, {
    required bool moveDuringLookup,
    bool holdBrowseAfterReturn = false,
  }) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    channelCount = 260;
    final targetPending = Completer<void>();
    final browsePending = Completer<void>();
    var returning = false;
    var browseReads = 0;
    var holdTarget = false;
    var targetStarted = false;
    var now = DateTime(2026, 1, 10, 10, 15);
    _fixtureWindowStart = guideLeftEdge(now);
    when(() => liveTvApi.getGuide(
      startDate: any(named: 'startDate'),
      endDate: any(named: 'endDate'),
      channelIds: any(named: 'channelIds'),
      fields: any(named: 'fields'),
      enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
      enableImages: any(named: 'enableImages'),
      enableUserData: any(named: 'enableUserData'),
      isMovie: any(named: 'isMovie'),
      userId: any(named: 'userId'),
    )).thenAnswer((call) async {
      final ids = call.namedArguments[#channelIds] as List<String>;
      if (holdBrowseAfterReturn && returning && ids.length > 1) {
        if (++browseReads == 1) throw TimeoutException('opening Movies page');
        if (browseReads == 2) await browsePending.future;
      }
      if (holdTarget && ids.length == 1 && ids.single == 'ch250') {
        targetStarted = true;
        await targetPending.future;
      }
      return {'Items': [
        for (final id in ids) ..._programsFor(id).take(1).map((p) => {...p, 'IsMovie': true}),
      ]};
    });
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, _) => LiveTvGuideScreen(
        now: () => now,
        initialFilter: (GuideFilter.movies, null),
      )),
      GoRoute(
        path: Destinations.liveTvPlayer,
        builder: (_, _) => const Scaffold(body: Text('Player')),
      ),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      routerConfig: router,
    ));
    await _pumpFrames(tester);
    final search = tester.widget<LocalSearchField>(find.byType(LocalSearchField));
    search.controller.text = moveDuringLookup ? 'Channel 1' : 'Channel 0';
    await _pumpFrames(tester);
    _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Player'), findsOneWidget);

    await GetIt.instance<UserPreferences>().set(UserPreferences.liveTvLastChannelId, 'ch250');
    now = now.add(const Duration(hours: 2));
    _fixtureWindowStart = guideLeftEdge(now);
    holdTarget = moveDuringLookup;
    returning = true;
    router.pop();
    await _pumpFrames(tester);

    if (moveDuringLookup) {
      expect(targetStarted, isTrue);
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await _pumpFrames(tester);
      final movedFocus = FocusManager.instance.primaryFocus;
      expect(movedFocus?.debugLabel, 'GuideChannel:1');
      targetPending.complete();
      await _pumpFrames(tester);
      expect(FocusManager.instance.primaryFocus, same(movedFocus));
      expect(search.controller.text, 'Channel 1');
      return;
    }
    expect(search.controller.text, isEmpty);
    if (holdBrowseAfterReturn) {
      expect(browseReads, 2);
      await _pumpFrames(tester);
      browsePending.complete();
      await _pumpFrames(tester);

      final focusedNode = FocusManager.instance.primaryFocus;
      expect(focusedNode?.debugLabel, startsWith('GuideChannel:'));
      final focused = find.byWidgetPredicate(
        (widget) => widget is Focus && widget.focusNode == focusedNode,
      );
      expect(
        find.descendant(
          of: focused,
          matching: find.widgetWithText(EpgChannelCell, 'Channel 250'),
        ),
        findsWidgets,
      );
    } else {
      expect(find.text('Channel 250'), findsWidgets);
      expect(_focusedLabel(), 'GuideChannel:250');
    }
  }

  testWidgets(
    'a searched Movies return can restore a station beyond the first page',
    (tester) => checkSearchedReturn(tester, moveDuringLookup: false),
  );

  testWidgets(
    'returning to Browse waits for its pending page before restoring focus',
    (tester) => checkSearchedReturn(
      tester,
      moveDuringLookup: false,
      holdBrowseAfterReturn: true,
    ),
  );

  testWidgets(
    'navigation wins over a pending Movies lookup after playback',
    (tester) => checkSearchedReturn(tester, moveDuringLookup: true),
  );
  for (final (query, nowNext) in [
    ('', false),
    ('Channel 0', false),
    ('Channel', false),
    ('Channel', true),
  ]) {
    testWidgets(
      'returning from the player focuses the last tuned channel (query: "$query", Now/Next: $nowNext)',
      (tester) async {
        tester.view.physicalSize = nowNext
            ? const Size(390, 730)
            : const Size(900, 700);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        final prefs = GetIt.instance<UserPreferences>();
        final lastIndex = nowNext ? 25 : 3;
        final lastChannel = 'ch$lastIndex';
        if (nowNext) {
          channelCount = _deferredChannelCount;
          await prefs.set(UserPreferences.epgMobileView, EpgMobileView.list);
        }

        final router = GoRouter(
          routes: [
            GoRoute(path: '/', builder: (_, _) => LiveTvGuideScreen(now: () => _fixtureNow)),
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

        final search = tester.widget<LocalSearchField>(
          find.byType(LocalSearchField),
        );
        search.controller.text = query;
        await _pumpFrames(tester);
        if (nowNext) {
          expect(find.byType(EpgNowNextCard), findsWidgets);
          expect(find.byKey(ValueKey(lastChannel)), findsNothing);
        }
        // Launch ch0 from the guide.
        _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        // Simulate a tune from the carousel while the guide is covered.
        await prefs.set(
          UserPreferences.liveTvLastChannelId,
          lastChannel,
        );

        router.pop();
        await tester.pumpAndSettle();

        expect(_focusedLabel(), 'GuideChannel:$lastIndex');
        expect(search.controller.text, query == 'Channel 0' ? '' : query);
      },
    );
  }

  testWidgets(
    'a back press re-homes to the channel the user has since tuned, not '
    'the one playing when the guide opened',
    (tester) async {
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
                  builder: (_) => LiveTvGuideScreen(now: () => _fixtureNow),
                ),
              ),
              child: const Text('open guide'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open guide'));
      await tester.pumpAndSettle();
      expect(find.byType(LiveTvGuideScreen), findsOneWidget);

      // Simulate the player having tuned ch2 while the guide sat underneath;
      // the guide itself never touches the preference here.
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvLastChannelId,
        'ch2',
      );

      // Page the window off live so back has somewhere to reset from.
      final before = _windowRangeText(tester);
      _nodeLabelled(tester, 'GuideWindowBar:0').requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final after = _windowRangeText(tester);
      expect(after, isNot(before), reason: 'window did not page');

      await tester.binding.handlePopRoute();
      // The reset now schedules its own frames for both deferred
      // postFrameCallbacks, so ordinary pumping settles it without waiting
      // on the guide's periodic display-clock timer.
      await tester.pumpAndSettle();

      // Back re-homed to the last-tuned channel (ch2), not the channel
      // playing when the guide opened (ch0) -- and did not exit the guide.
      expect(find.byType(LiveTvGuideScreen), findsOneWidget);
      expect(_focusedLabel(), 'GuideChannel:2');
    },
  );

  testWidgets(
    'a back press re-homes to row 0 when no channel has ever been tuned',
    (tester) async {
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
                  builder: (_) => LiveTvGuideScreen(now: () => _fixtureNow),
                ),
              ),
              child: const Text('open guide'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open guide'));
      await tester.pumpAndSettle();
      expect(find.byType(LiveTvGuideScreen), findsOneWidget);

      // liveTvLastChannelId is empty (never tuned), so the guide entered on
      // row 0 by falling back to it in _scheduleInitialChannelFocus. Move
      // focus onto another channel and page the window off live.
      _nodeLabelled(tester, 'GuideChannel:3').requestFocus();
      await tester.pumpAndSettle();

      final before = _windowRangeText(tester);
      _nodeLabelled(tester, 'GuideWindowBar:0').requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final after = _windowRangeText(tester);
      expect(after, isNot(before), reason: 'window did not page');

      await tester.binding.handlePopRoute();
      // The reset now schedules its own frames for both deferred
      // postFrameCallbacks, so ordinary pumping settles it without waiting
      // on the guide's periodic display-clock timer.
      await tester.pumpAndSettle();

      // Back re-homed to row 0, not exited the guide -- even though no
      // channel has ever actually been tuned.
      expect(find.byType(LiveTvGuideScreen), findsOneWidget);
      expect(_focusedLabel(), 'GuideChannel:0');
    },
  );

  testWidgets(
    'a genre filter that swaps a focused row\'s channel updates the hero '
    'band',
    (tester) async {
      // ch5 is the only favorite; switching to favorites collapses the
      // lineup to that one channel, so row 0 -- still focused from entry --
      // now holds ch5 instead of the entry channel ch0.
      final favoriteChannel = _channelRaw(5)
        ..['UserData'] = <String, dynamic>{'IsFavorite': true};
      when(
        () => liveTvApi.getChannels(
          startIndex: any(named: 'startIndex'),
          limit: any(named: 'limit'),
          sortBy: any(named: 'sortBy'),
          sortOrder: any(named: 'sortOrder'),
          fields: any(named: 'fields'),
          enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer(
        (_) async => <String, dynamic>{
          'Items': [
            for (var i = 0; i < channelCount; i++)
              if (i == 5) favoriteChannel else _channelRaw(i),
          ],
        },
      );

      await pumpGuide(tester);

      // Put real focus on row 0 (the entry channel, ch0) and confirm the
      // hero band describes it before the filter changes anything.
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pumpAndSettle();
      expect(
        tester.widget<EpgHeroPreview>(find.byType(EpgHeroPreview)).title,
        'Channel 0',
      );

      final filterRail = tester.widget<EpgFilterRail>(
        find.byType(EpgFilterRail),
      );
      filterRail.onSelect(GuideFilter.values.indexOf(GuideFilter.favorites));
      await tester.pumpAndSettle();

      // Row 0's FocusNode is still the one focused (true -> true fires no
      // onFocusChange), but it now holds ch5. The hero band must describe
      // the channel actually in that row, not the pre-filter one.
      expect(_focusedLabel(), 'GuideChannel:0');
      expect(
        tester.widget<EpgHeroPreview>(find.byType(EpgHeroPreview)).title,
        'Channel 5',
      );
    },
  );
}
