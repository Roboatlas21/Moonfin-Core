import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:playback_core/playback_core.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_now_next_card.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_program_cell.dart';
import 'package:moonfin/ui/screens/livetv/guide/guide_window.dart';
import 'package:moonfin/ui/screens/livetv/live_tv_guide_screen.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockMediaServerClient extends Mock implements MediaServerClient {}

class _MockLiveTvApi extends Mock implements LiveTvApi {}

class _MockPlaybackManager extends Mock implements PlaybackManager {}

/// The window's left edge, computed exactly as the screen computes it: the
/// previous quarter hour less the fifteen-minute back-slice. Captured once per
/// test so the fixture and the screen share one origin.
late DateTime _windowStart;

/// `AlertDialog.adaptive` builds a private subclass, which `find.byType` will
/// not match, so match the supertype instead.
final Finder _alertDialog = find.byWidgetPredicate((w) => w is AlertDialog);

Map<String, dynamic> _channelRaw(String id, String name) => <String, dynamic>{
  'Id': id,
  'Name': name,
  'ChannelNumber': '1',
  'ImageTags': <String, dynamic>{},
  'UserData': <String, dynamic>{'IsFavorite': false},
};

/// A program clipped to the same window every case shares, so cell 0 is
/// always this program regardless of how short its real span is.
Map<String, dynamic> _programRaw({
  required String channelId,
  required DateTime start,
  required DateTime end,
  bool isSeries = false,
  bool hasTimer = false,
  bool hasSeriesTimer = false,
}) => <String, dynamic>{
  'Id': '$channelId-p',
  'ChannelId': channelId,
  'Name': '$channelId show',
  'StartDate': start.toIso8601String(),
  'EndDate': end.toIso8601String(),
  'IsSeries': isSeries,
  if (hasTimer) 'TimerId': '$channelId-t',
  if (hasSeriesTimer) 'SeriesTimerId': '$channelId-s',
};

/// Every focus node in the guide carries a debug label, the only handle a
/// test has on the rows' private nodes. Shared with guide_navigation_widget_test.dart.
FocusNode _nodeLabelled(WidgetTester tester, String label) => tester
    .widgetList<Focus>(find.byType(Focus))
    .map((focus) => focus.focusNode)
    .whereType<FocusNode>()
    .firstWhere((node) => node.debugLabel == label);

/// Whether the widget subtree rooted at the current primary focus contains a
/// [Text] with the given data. Used instead of comparing [FocusNode] identity
/// directly, since Material buttons own their focus nodes internally.
bool _primaryFocusHasText(String text) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  var found = false;
  void visit(Element element) {
    if (found) return;
    final widget = element.widget;
    if (widget is Text && widget.data == text) {
      found = true;
      return;
    }
    element.visitChildren(visit);
  }

  visit(context as Element);
  return found;
}

void _expectFocusedProgramAction(String label) {
  expect(
    FocusManager.instance.primaryFocus?.debugLabel,
    'GuideProgramDialogDefaultAction',
  );
  expect(_primaryFocusHasText(label), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _MockMediaServerClient client;
  late _MockLiveTvApi liveTvApi;
  late List<Map<String, dynamic>> channels;
  late List<Map<String, dynamic>> programs;
  late UserRepository users;

  PrivateUser viewer({required bool canManageLiveTv}) => PrivateUser(
    id: 'user',
    name: 'Viewer',
    serverId: 's1',
    accessToken: 't',
    lastUsed: DateTime(2026),
    canManageLiveTv: canManageLiveTv,
  );

  setUp(() async {
    await GetIt.instance.reset();
    SharedPreferences.setMockInitialValues(const {});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<PreferenceStore>(store);
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
    users = UserRepository()..setCurrentUser(viewer(canManageLiveTv: true));
    GetIt.instance.registerSingleton<UserRepository>(users);

    channels = <Map<String, dynamic>>[];
    programs = <Map<String, dynamic>>[];
    _windowStart = guideLeftEdge(DateTime.now());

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

    when(
      () => liveTvApi.getChannels(
        startIndex: any(named: 'startIndex'),
        limit: any(named: 'limit'),
        sortBy: any(named: 'sortBy'),
        sortOrder: any(named: 'sortOrder'),
        fields: any(named: 'fields'),
        enableTotalRecordCount: any(named: 'enableTotalRecordCount'),
        userId: any(named: 'userId'),
        addCurrentProgram: any(named: 'addCurrentProgram'),
      ),
    ).thenAnswer((_) async => <String, dynamic>{'Items': channels});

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
    ).thenAnswer((_) async => <String, dynamic>{'Items': programs});

    GetIt.instance.registerSingleton<MediaServerClient>(client);
  });

  tearDown(() async {
    await GetIt.instance.reset();
  });

  Future<void> pumpGuide(
    WidgetTester tester, {
    Size size = const Size(900, 700),
    DateTime Function() now = DateTime.now,
    bool miniPlayerMode = false,
    ValueChanged<String>? onChannelSelected,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final guide = LiveTvGuideScreen(
      now: now,
      miniPlayerMode: miniPlayerMode,
      embedded: miniPlayerMode,
      onChannelSelected: miniPlayerMode
          ? (selection) => onChannelSelected?.call(selection.channel.id)
          : null,
      onClose: miniPlayerMode ? () {} : null,
    );

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        // Embedded mode drops the guide's own Scaffold because the host
        // supplies it. Stand in for that host here.
        home: miniPlayerMode
            ? Material(color: Colors.black, child: guide)
            : guide,
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openDialogOnRow0(WidgetTester tester) async {
    _nodeLabelled(tester, 'GuideProgramRow0:0').requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
  }

  /// The back chevron is the one way to see programs that ended before the
  /// live window opened.
  Future<void> pageBackOnce(WidgetTester tester) async {
    _nodeLabelled(tester, 'GuideWindowBar:0').requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'opening the dialog leaves Watch holding primary focus, not Record',
    (tester) async {
      channels = [_channelRaw('cA', 'Channel A')];
      // Spans the whole window, whatever width the surface derives, so the
      // program is neither ended nor future and cell 0 is always it.
      programs = [
        _programRaw(
          channelId: 'cA',
          start: _windowStart.subtract(const Duration(minutes: 30)),
          end: _windowStart.add(const Duration(hours: 13)),
        ),
      ];

      await pumpGuide(tester);
      await openDialogOnRow0(tester);

      expect(_alertDialog, findsOneWidget);
      final l10n = AppLocalizations.of(tester.element(_alertDialog));
      _expectFocusedProgramAction(l10n.watch);
      expect(_primaryFocusHasText(l10n.record), isFalse);
    },
  );

  group('TV Now and Next', () {
    setUp(() async {
      PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
      addTearDown(
        () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
      );
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.epgTvNowNext,
        true,
      );
      users.setCurrentUser(viewer(canManageLiveTv: false));
      channels = [_channelRaw('A', 'First'), _channelRaw('B', 'Second')];
      final now = DateTime.now();
      // The two Next programs do not overlap, so time-based focus would drift.
      for (final (id, minutes) in [('A', 5), ('B', 90)]) {
        final next = now.add(Duration(minutes: minutes));
        programs.add(
          _programRaw(channelId: id, start: _windowStart, end: next),
        );
        for (var i = 0; i < 2; i++) {
          programs.add({
            ..._programRaw(
              channelId: id,
              start: next.add(Duration(minutes: 30 * i)),
              end: next.add(Duration(minutes: 30 * (i + 1))),
            ),
            'Id': '$id-$i',
            'Name': '$id upcoming $i',
          });
        }
      }
    });

    Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    testWidgets('one focus target per channel and Right opens its schedule', (
      tester,
    ) async {
      await pumpGuide(tester);
      expect(find.text('Now'), findsOneWidget);
      expect(find.text('Next'), findsOneWidget);
      expect(find.byIcon(Icons.calendar_today), findsNothing);
      expect(find.byIcon(Icons.sort), findsNothing);
      final cells = find.byType(EpgProgramCell);
      expect(tester.widgetList<EpgProgramCell>(cells).map((c) => c.title), [
        'A show',
        'A upcoming 0',
        'B show',
        'B upcoming 0',
      ]);
      expect(tester.getSize(cells.at(0)), tester.getSize(cells.at(1)));
      expect(
        tester.widget<EpgProgramCell>(cells.at(1)).episodeLine,
        isNotEmpty,
      );
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pumpAndSettle();
      expect(find.byType(EpgProgramCell), findsNWidgets(4));
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(_nodeLabelled(tester, 'GuideChannel:1').hasPrimaryFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(find.text('Second schedule'), findsOneWidget);
      expect(find.text('B upcoming 1'), findsOneWidget);
      expect(find.text('A upcoming 0'), findsNothing);
      expect(_nodeLabelled(tester, 'GuideSchedule').hasPrimaryFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowLeft);
      expect(_nodeLabelled(tester, 'GuideChannel:1').hasPrimaryFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowUp);
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(_nodeLabelled(tester, 'GuideFilter:0').hasPrimaryFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(_nodeLabelled(tester, 'GuideChannel:0').hasPrimaryFocus, isTrue);
    });

    testWidgets('OK tunes the row even with one-click off and no next show', (
      tester,
    ) async {
      programs.removeWhere((p) => p['ChannelId'] == 'B' && p['Id'] != 'B-p');
      final tuned = <String>[];
      await pumpGuide(
        tester,
        miniPlayerMode: true,
        onChannelSelected: tuned.add,
      );
      _nodeLabelled(tester, 'GuideChannel:1').requestFocus();
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.select);
      expect(tuned, ['B']);
      expect(_alertDialog, findsNothing);
    });

    testWidgets(
      'the live schedule entry offers Record even with one-click on',
      (tester) async {
        users.setCurrentUser(viewer(canManageLiveTv: true));
        await GetIt.instance<UserPreferences>().set(
          UserPreferences.liveTvPlayImmediately,
          true,
        );
        programs.first['Overview'] = 'The current program description';
        await pumpGuide(tester);
        _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
        await tester.pumpAndSettle();
        await press(tester, LogicalKeyboardKey.arrowUp);
        expect(_nodeLabelled(tester, 'GuideWindowBar:5').hasPrimaryFocus, isTrue);
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.arrowRight);
        expect(find.text('First schedule'), findsOneWidget);
        expect(find.text('The current program description'), findsNWidgets(2));
        expect(find.text('Now'), findsOneWidget);
        expect(find.text('Next'), findsOneWidget);
        await press(tester, LogicalKeyboardKey.select);
        final l10n = AppLocalizations.of(tester.element(_alertDialog));
        expect(find.text(l10n.record), findsOneWidget);
        _expectFocusedProgramAction(l10n.watch);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(_nodeLabelled(tester, 'GuideChannel:0').hasPrimaryFocus, isTrue);
      },
    );

    testWidgets(
      'the mini-player schedule opens future details without recording',
      (tester) async {
        final tuned = <String>[];
        await pumpGuide(
          tester,
          miniPlayerMode: true,
          onChannelSelected: tuned.add,
        );
        _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
        await tester.pumpAndSettle();
        await press(tester, LogicalKeyboardKey.arrowRight);
        expect(_nodeLabelled(tester, 'GuideMiniPlayer').context?.mounted, isTrue);
        await press(tester, LogicalKeyboardKey.arrowUp);
        expect(_nodeLabelled(tester, 'GuideMiniPlayer').hasPrimaryFocus, isTrue);
        await press(tester, LogicalKeyboardKey.arrowDown);
        expect(_nodeLabelled(tester, 'GuideSchedule').hasPrimaryFocus, isTrue);
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.select);
        final l10n = AppLocalizations.of(tester.element(_alertDialog));
        expect(find.text(l10n.watchChannelLive), findsOneWidget);
        expect(find.text(l10n.favoriteChannel), findsOneWidget);
        expect(find.text(l10n.record), findsNothing);
        expect(tuned, isEmpty);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        await press(tester, LogicalKeyboardKey.select);
        expect(find.text(l10n.watchChannelLive), findsOneWidget);
      },
    );

    testWidgets('only the focused control is highlighted in the schedule', (
      tester,
    ) async {
      await pumpGuide(tester, miniPlayerMode: true);
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.arrowRight);

      Color borderFor(String title) {
        final row = find.ancestor(
          of: find.descendant(of: find.byType(ListView), matching: find.text(title)),
          matching: find.byType(Container),
        );
        final decoration =
            tester.widget<Container>(row).decoration! as BoxDecoration;
        return decoration.border!.top.color;
      }

      final accent = borderFor('A show');
      expect(accent, isNot(Colors.transparent));
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(borderFor('A show'), Colors.transparent);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(borderFor('A show'), accent);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(borderFor('A upcoming 1'), accent);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(_nodeLabelled(tester, 'GuideScheduleBack').hasPrimaryFocus, isTrue);
      expect(borderFor('A upcoming 1'), Colors.transparent);
    });

    testWidgets('a long schedule scrolls at large text size and restores focus', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final start = DateTime.now().add(const Duration(hours: 2));
      for (var i = 0; i < 12; i++) {
        programs.add({
          ..._programRaw(
            channelId: 'A',
            start: start.add(Duration(minutes: 10 * i)),
            end: start.add(Duration(minutes: 10 * (i + 1))),
          ),
          'Id': 'later-$i',
          'Name': 'Later $i',
          'Overview': 'An extended description of the program on this channel.',
        });
      }
      await pumpGuide(tester);
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.arrowRight);
      for (var i = 0; i < 14; i++) {
        await press(tester, LogicalKeyboardKey.arrowDown);
      }
      expect(find.text('Later 11'), findsNWidgets(2));
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(_nodeLabelled(tester, 'GuideScheduleBack').hasPrimaryFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(_nodeLabelled(tester, 'GuideSchedule').hasPrimaryFocus, isTrue);
      expect(find.text('Later 11'), findsNWidgets(2));
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.select);
      expect(_nodeLabelled(tester, 'GuideChannel:0').hasPrimaryFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowRight);
      await press(tester, LogicalKeyboardKey.arrowLeft);
      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(find.text('A show'), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    });

    Future<void> openTimedSchedule(
      WidgetTester tester,
      DateTime start,
      DateTime Function() now,
      int count,
    ) async {
      programs = [
        for (var i = 0; i < count; i++)
          {
            ..._programRaw(
              channelId: 'A',
              start: start.add(Duration(minutes: 10 * i)),
              end: start.add(Duration(minutes: 10 * (i + 1))),
            ),
            'Id': 'show-$i',
            'Name': 'Listing $i',
          },
      ];
      await pumpGuide(tester, now: now);
      _nodeLabelled(tester, 'GuideChannel:0').requestFocus();
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.arrowRight);
    }

    testWidgets('Down across a program boundary keeps the selected details', (
      tester,
    ) async {
      final start = DateTime(2026, 1, 10, 10);
      var now = start;
      await openTimedSchedule(tester, start, () => now, 3);
      now = start.add(const Duration(minutes: 10));
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(find.text('Listing 1'), findsNWidgets(2));
      await press(tester, LogicalKeyboardKey.select);
      expect(
        find.descendant(of: _alertDialog, matching: find.text('Listing 1')),
        findsOneWidget,
      );
    });

    testWidgets('the selected listing stays visible when an earlier show ends', (
      tester,
    ) async {
      final start = DateTime(2026, 1, 10, 10);
      var now = start;
      await openTimedSchedule(tester, start, () => now, 20);
      for (var i = 0; i < 19; i++) {
        await press(tester, LogicalKeyboardKey.arrowDown);
      }
      for (var i = 0; i < 12; i++) {
        await press(tester, LogicalKeyboardKey.arrowUp);
      }
      final list = find.byType(ListView);
      final title = find.descendant(of: list, matching: find.text('Listing 7'));
      expect(title.hitTestable(), findsOneWidget);
      now = start.add(const Duration(minutes: 11));
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      expect(title.hitTestable(), findsOneWidget);
      expect(_nodeLabelled(tester, 'GuideSchedule').hasPrimaryFocus, isTrue);

      await tester.drag(list, const Offset(0, -2000));
      await tester.pumpAndSettle();
      final later = find.descendant(of: list, matching: find.text('Listing 19'));
      expect(later.hitTestable(), findsOneWidget);
      await tester.pump(const Duration(seconds: 15));
      await tester.pumpAndSettle();
      expect(later.hitTestable(), findsOneWidget);
    });

    testWidgets('phones still use the existing Now and Next cards', (
      tester,
    ) async {
      PlatformDetection.setInterfaceLayout(InterfaceLayout.phone);
      await pumpGuide(tester, size: const Size(430, 900));
      final card = tester.widget<EpgNowNextCard>(
        find.byType(EpgNowNextCard).first,
      );
      expect(card.nowTitle, 'A show');
      expect(card.nextLabel, contains('A upcoming 0'));
      expect(find.byType(EpgProgramCell), findsNothing);
    });

    testWidgets('changing the layout restores the timeline on the open guide', (
      tester,
    ) async {
      await pumpGuide(tester);
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.epgTvNowNext,
        false,
      );
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.calendar_today), findsOneWidget);
      expect(find.byIcon(Icons.sort), findsOneWidget);
      expect(find.text('Next'), findsNothing);
    });

    testWidgets('changing guide layout keeps the station and remote focus', (
      tester,
    ) async {
      final prefs = GetIt.instance<UserPreferences>();
      await prefs.set(UserPreferences.epgTvNowNext, false);
      final tuned = <String>[];
      await pumpGuide(tester, miniPlayerMode: true, onChannelSelected: tuned.add);
      _nodeLabelled(tester, 'GuideProgramRow1:0').requestFocus();
      await tester.pumpAndSettle();
      expect(_nodeLabelled(tester, 'GuideProgramRow1:0').hasPrimaryFocus, isTrue);
      await prefs.set(UserPreferences.epgTvNowNext, true);
      await tester.pumpAndSettle();
      expect(_nodeLabelled(tester, 'GuideChannel:1').hasPrimaryFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(_nodeLabelled(tester, 'GuideChannel:0').hasPrimaryFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.select);
      expect(tuned, ['B']);
      await prefs.set(UserPreferences.epgTvNowNext, false);
      await tester.pumpAndSettle();
      expect(_nodeLabelled(tester, 'GuideChannel:1').hasPrimaryFocus, isTrue);
      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(_nodeLabelled(tester, 'GuideProgramRow1:0').hasPrimaryFocus, isTrue);
    });
  });

  group('immediate playback', () {
    setUp(() async {
      PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
      addTearDown(
        () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
      );
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.liveTvPlayImmediately,
        true,
      );
      channels = [_channelRaw('cA', 'Channel A')];
    });

    Future<void> pressOk(WidgetTester tester, {int cell = 0}) async {
      _nodeLabelled(tester, 'GuideProgramRow0:$cell').requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
    }

    testWidgets('one press tunes a live program in the player guide', (
      tester,
    ) async {
      users.setCurrentUser(viewer(canManageLiveTv: false));
      programs = [
        _programRaw(
          channelId: 'cA',
          start: _windowStart,
          end: _windowStart.add(const Duration(hours: 1)),
        ),
      ];
      final tuned = <String>[];
      await pumpGuide(tester, miniPlayerMode: true, onChannelSelected: tuned.add);
      await pressOk(tester);
      expect(tuned, ['cA']);
      expect(_alertDialog, findsNothing);
    });

    testWidgets('one-click playback uses the guide clock at the start of a show', (
      tester,
    ) async {
      final start = DateTime(2026, 1, 10, 10);
      programs = [
        _programRaw(
          channelId: 'cA',
          start: start,
          end: start.add(const Duration(hours: 1)),
        ),
      ];
      final tuned = <String>[];
      await pumpGuide(
        tester,
        now: () => start,
        miniPlayerMode: true,
        onChannelSelected: tuned.add,
      );
      await pressOk(tester);
      expect(tuned, ['cA']);
      expect(_alertDialog, findsNothing);
    });

    testWidgets('the full guide goes live even during a recording', (
      tester,
    ) async {
      programs = [
        _programRaw(
          channelId: 'cA',
          start: _windowStart,
          end: _windowStart.add(const Duration(hours: 1)),
          hasTimer: true,
        ),
      ];
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const LiveTvGuideScreen()),
          GoRoute(
            path: Destinations.liveTvPlayer,
            builder: (_, _) => const Scaffold(body: Text('Live player')),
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
      await pressOk(tester);
      expect(find.text('Live player'), findsOneWidget);
      verifyNever(
        () => liveTvApi.getRecordings(isInProgress: true, fields: 'DateCreated'),
      );
    });

    for (final past in [false, true]) {
      final whenAired = past ? 'past' : 'future';
      testWidgets('a $whenAired program still opens details', (tester) async {
        programs = [
          _programRaw(
            channelId: 'cA',
            start: _windowStart.add(Duration(hours: past ? -24 : 1)),
            end: past ? _windowStart : _windowStart.add(const Duration(hours: 2)),
          ),
        ];
        await pumpGuide(tester);
        if (past) await pageBackOnce(tester);
        // A future airing follows a gap in the current window.
        await pressOk(tester, cell: past ? 0 : 1);
        expect(_alertDialog, findsOneWidget);
      });
    }
  });

  testWidgets('an ended series program offers no single-episode record '
      'action but offers series recording', (tester) async {
    channels = [_channelRaw('cB', 'Channel B')];
    programs = [
      _programRaw(
        channelId: 'cB',
        // Ends before the live window opens, so it has ended whatever the
        // clock reads, and it fills the whole paged-back window.
        start: _windowStart.subtract(const Duration(days: 1)),
        end: _windowStart.subtract(const Duration(minutes: 5)),
        isSeries: true,
      ),
    ];

    await pumpGuide(tester);
    await pageBackOnce(tester);
    await openDialogOnRow0(tester);

    expect(_alertDialog, findsOneWidget);
    final l10n = AppLocalizations.of(tester.element(_alertDialog));
    expect(find.text(l10n.record), findsNothing);
    expect(find.text(l10n.cancelRecordingAction), findsNothing);
    expect(find.text(l10n.recordSeries), findsOneWidget);
  });

  testWidgets('an ended non-series program offers no record action and no '
      'series action either', (tester) async {
    channels = [_channelRaw('cC', 'Channel C')];
    programs = [
      _programRaw(
        channelId: 'cC',
        start: _windowStart.subtract(const Duration(days: 1)),
        end: _windowStart.subtract(const Duration(minutes: 5)),
        isSeries: false,
      ),
    ];

    await pumpGuide(tester);
    await pageBackOnce(tester);
    await openDialogOnRow0(tester);

    expect(_alertDialog, findsOneWidget);
    final l10n = AppLocalizations.of(tester.element(_alertDialog));
    expect(find.text(l10n.record), findsNothing);
    expect(find.text(l10n.cancelRecordingAction), findsNothing);
    expect(find.text(l10n.recordSeries), findsNothing);
    expect(find.text(l10n.cancelSeriesRecording), findsNothing);
  });

  testWidgets('a program recording right now focuses cancelling it, not '
      'Watch', (tester) async {
    channels = [_channelRaw('cE', 'Channel E')];
    programs = [
      _programRaw(
        channelId: 'cE',
        start: _windowStart.subtract(const Duration(minutes: 30)),
        end: _windowStart.add(const Duration(hours: 13)),
        hasTimer: true,
      ),
    ];

    await pumpGuide(tester);
    await openDialogOnRow0(tester);

    expect(_alertDialog, findsOneWidget);
    final l10n = AppLocalizations.of(tester.element(_alertDialog));
    _expectFocusedProgramAction(l10n.cancelRecordingAction);
    expect(_primaryFocusHasText(l10n.watch), isFalse);
  });

  testWidgets('a user who may not manage recordings gets no record, series or '
      'cancel action', (tester) async {
    users.setCurrentUser(viewer(canManageLiveTv: false));
    channels = [_channelRaw('cG', 'Channel G')];
    programs = [
      _programRaw(
        channelId: 'cG',
        start: _windowStart.subtract(const Duration(minutes: 30)),
        end: _windowStart.add(const Duration(hours: 13)),
        isSeries: true,
        hasTimer: true,
        hasSeriesTimer: true,
      ),
    ];

    await pumpGuide(tester);
    await openDialogOnRow0(tester);

    expect(_alertDialog, findsOneWidget);
    final l10n = AppLocalizations.of(tester.element(_alertDialog));
    for (final label in [
      l10n.record,
      l10n.cancelRecordingAction,
      l10n.recordSeries,
      l10n.cancelSeriesRecording,
      l10n.seriesRecordingSettings,
      l10n.addToMyRecordings,
      l10n.addSeriesToMyRecordings,
    ]) {
      expect(find.text(label), findsNothing, reason: label);
    }
    expect(find.text(l10n.watch), findsOneWidget);
  });

  testWidgets('a series rule that skips this showing says so and offers '
      'Series Settings', (tester) async {
    channels = [_channelRaw('cF', 'Channel F')];
    programs = [
      _programRaw(
        channelId: 'cF',
        start: _windowStart.subtract(const Duration(minutes: 30)),
        end: _windowStart.add(const Duration(hours: 13)),
        isSeries: true,
        hasSeriesTimer: true,
      ),
    ];

    await pumpGuide(tester);
    await openDialogOnRow0(tester);

    final l10n = AppLocalizations.of(tester.element(_alertDialog));
    expect(find.text(l10n.seriesRecordingSkipsShowing), findsOneWidget);
    expect(find.text(l10n.seriesRecordingSettings), findsOneWidget);
    expect(find.text(l10n.cancelSeriesRecording), findsOneWidget);
  });

  testWidgets('a showing the series rule will record offers Series Settings '
      'without the skip note', (tester) async {
    channels = [_channelRaw('cG', 'Channel G')];
    programs = [
      _programRaw(
        channelId: 'cG',
        start: _windowStart.subtract(const Duration(minutes: 30)),
        end: _windowStart.add(const Duration(hours: 13)),
        isSeries: true,
        hasTimer: true,
        hasSeriesTimer: true,
      ),
    ];

    await pumpGuide(tester);
    await openDialogOnRow0(tester);

    final l10n = AppLocalizations.of(tester.element(_alertDialog));
    expect(find.text(l10n.seriesRecordingSkipsShowing), findsNothing);
    expect(find.text(l10n.seriesRecordingSettings), findsOneWidget);
  });

  testWidgets('a series without a recording rule offers no Series Settings '
      'and no skip note', (tester) async {
    channels = [_channelRaw('cH', 'Channel H')];
    programs = [
      _programRaw(
        channelId: 'cH',
        start: _windowStart.subtract(const Duration(minutes: 30)),
        end: _windowStart.add(const Duration(hours: 13)),
        isSeries: true,
      ),
    ];

    await pumpGuide(tester);
    await openDialogOnRow0(tester);

    final l10n = AppLocalizations.of(tester.element(_alertDialog));
    expect(find.text(l10n.recordSeries), findsOneWidget);
    expect(find.text(l10n.seriesRecordingSettings), findsNothing);
    expect(find.text(l10n.seriesRecordingSkipsShowing), findsNothing);
  });

  testWidgets('arrow keys move between sort options instead of committing one '
      'and closing', (tester) async {
    channels = [_channelRaw('cF', 'Channel F')];
    programs = [
      _programRaw(
        channelId: 'cF',
        start: _windowStart.subtract(const Duration(minutes: 30)),
        end: _windowStart.add(const Duration(hours: 13)),
      ),
    ];

    await pumpGuide(tester);
    await tester.tap(find.byIcon(Icons.sort));
    await tester.pumpAndSettle();
    expect(_alertDialog, findsOneWidget);

    final first = ChannelSortBy.values.first;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();

    expect(_alertDialog, findsOneWidget, reason: 'the dialog must stay open');
    expect(
      _primaryFocusHasText(ChannelSortBy.values[1].displayName),
      isTrue,
      reason: 'DOWN moves focus to the next option',
    );
    expect(
      GetIt.instance<UserPreferences>().get(
        UserPreferences.liveTvChannelSortBy,
      ),
      first,
      reason: 'moving must not commit a sort',
    );
  });

  testWidgets('in miniPlayerMode a focused channel previews what it airs', (
    tester,
  ) async {
    channels = [_channelRaw('cD', 'Channel D'), _channelRaw('cE', 'Channel E')];
    programs = [
      for (final id in ['cD', 'cE'])
        {
          ..._programRaw(
            channelId: id,
            start: _windowStart.subtract(const Duration(minutes: 30)),
            end: _windowStart.add(const Duration(hours: 13)),
          ),
          'Overview': 'About $id',
        },
    ];

    await pumpGuide(tester, miniPlayerMode: true);
    _nodeLabelled(tester, 'GuideChannel:1').requestFocus();
    await tester.pumpAndSettle();

    expect(find.text('About cE'), findsOneWidget);
    expect(find.text('About cD'), findsNothing);
  });

  testWidgets('in miniPlayerMode centre-press offers options, Watch tunes', (
    tester,
  ) async {
    channels = [_channelRaw('cD', 'Channel D')];
    programs = [
      _programRaw(
        channelId: 'cD',
        start: _windowStart.subtract(const Duration(minutes: 30)),
        end: _windowStart.add(const Duration(hours: 13)),
      ),
    ];
    String? tunedChannelId;

    await pumpGuide(
      tester,
      miniPlayerMode: true,
      onChannelSelected: (id) => tunedChannelId = id,
    );
    await openDialogOnRow0(tester);

    expect(_alertDialog, findsOneWidget);
    expect(tunedChannelId, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(_alertDialog, findsNothing);
    expect(tunedChannelId, 'cD');
  });
}
