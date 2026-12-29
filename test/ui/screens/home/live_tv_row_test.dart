import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/models/home_row.dart';
import 'package:moonfin/data/services/theme_music_service.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:moonfin/ui/screens/home/home_row_source.dart';
import 'package:moonfin/ui/screens/home/home_screen.dart';
import 'package:moonfin/ui/screensaver/screensaver_controller.dart';
import 'package:moonfin/ui/widgets/focus/locked_focus_row.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:playback_core/playback_core.dart';

import '../../widgets/bottom_nav/bottom_nav_fakes.dart';

class _Rows extends Mock implements HomeRowSource {}

class _Music extends Mock implements ThemeMusicService {}

class _Screensaver extends Mock implements ScreensaverController {}

void main() {
  tearDown(tearDownBottomNav);

  for (final allowed in [false, true]) {
    testWidgets('Live TV home shortcuts with canManageLiveTv=$allowed', (
      tester,
    ) async {
      final setup = await setUpBottomNav();
      PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final viewer = PrivateUser(
        id: 'user',
        name: 'Viewer',
        serverId: 's1',
        accessToken: 't',
        lastUsed: DateTime(2026),
        canManageLiveTv: allowed,
      );
      final getIt = GetIt.instance;
      await getIt.unregister<UserRepository>();
      getIt.registerSingleton<UserRepository>(
        UserRepository()..setCurrentUser(viewer),
        dispose: (users) => users.dispose(),
      );
      getIt.registerSingleton<PlaybackArbiter>(PlaybackArbiter());
      getIt.registerSingleton<ThemeMusicService>(_Music());
      final screensaver = _Screensaver();
      when(() => screensaver.visible).thenReturn(ValueNotifier(false));
      getIt.registerSingleton<ScreensaverController>(screensaver);

      final rows = _Rows();
      when(() => rows.isLoading).thenReturn(false);
      when(() => rows.hasDeferredSections).thenReturn(false);
      when(() => rows.rows).thenReturn(const [
        HomeRow(id: 'liveTv', title: 'Live TV', rowType: HomeRowType.liveTv),
      ]);
      await tester.pumpWidget(
        bottomNavApp(
          chrome: false,
          child: HomeRowList(
            viewModel: rows,
            mediaBarViewModel: null,
            prefs: setup.prefs,
            selectedItemNotifier: ValueNotifier<AggregatedItem?>(null),
            onItemSelected: (_, {preserveBackground = false}) {},
            isHoverPausedNotifier: ValueNotifier(false),
            isScrolledToTopNotifier: ValueNotifier(true),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Home builds tiles lazily. Check the whole row, including offscreen tiles.
      final row = tester.widget<LockedFocusRow>(
        find.byWidgetPredicate((w) => w is LockedFocusRow, skipOffstage: false),
      );
      expect(row.items.map((item) => item.destination), [
        Destinations.liveTvGuide,
        if (allowed) ...[
          Destinations.liveTvRecordings,
          Destinations.liveTvSchedule,
          Destinations.liveTvSeriesRecordings,
        ],
      ]);
    });
  }
}
