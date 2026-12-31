import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/ui/screens/livetv/epg/widgets/epg_hero_preview.dart';
import 'package:moonfin/util/platform_detection.dart';

void main() {
  group('TV preview', () {
    setUp(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.tv));
    tearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));

    testWidgets('large text leaves the synopsis inside the TV preview', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        const MaterialApp(
          home: Align(
            child: EpgHeroPreview(
              title: 'Channel',
              programTitle: 'News',
              timeLabel: '7:00 - 8:00',
              genreLabel: 'News',
              synopsis: 'News from around the world.',
              isLive: true,
              apple: false,
              compact: true,
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(
        tester.getSize(find.byType(EpgHeroPreview)).height,
        EpgHeroPreview.compactHeight,
      );
    });

    testWidgets('a four-line TV synopsis scrolls even when the band has room', (
      tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Align(
            child: EpgHeroPreview(
              title: 'Channel',
              programTitle: 'News',
              timeLabel: '7:00 - 8:00',
              genreLabel: 'News',
              synopsis: 'First\nSecond\nThird\nFourth',
              isLive: true,
              apple: false,
              compact: true,
            ),
          ),
        ),
      );
      final position = tester.state<ScrollableState>(find.byType(Scrollable)).position;
      expect(position.maxScrollExtent, greaterThan(0));
      expect(position.viewportDimension, closeTo(3 * position.maxScrollExtent, 1));
    });
  });

  testWidgets('compact standalone hero keeps a fixed height', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        // The hero sizes itself only when its parent leaves the height loose,
        // which is what the guide's Column gives it.
        home: Align(
          alignment: Alignment.topCenter,
          child: EpgHeroPreview(
            title: 'Program',
            timeLabel: '7:00 - 8:00',
            genreLabel: 'Drama',
            synopsis:
                'A synopsis that continues onto a second line for context.',
            isLive: false,
            apple: false,
            compact: true,
          ),
        ),
      ),
    );

    expect(
      tester.getSize(find.byType(EpgHeroPreview)).height,
      EpgHeroPreview.compactHeight,
    );
  });
}
