import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/util/platform_detection.dart';

void testWidgetsWithLayout(
  InterfaceLayout layout,
  String description,
  WidgetTesterCallback test, {
  TestVariant<Object?> variant = const DefaultTestVariant(),
}) {
  group('${layout.name} layout', () {
    setUp(() => PlatformDetection.setInterfaceLayout(layout));
    tearDown(
      () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
    );
    testWidgets(description, test, variant: variant);
  });
}
