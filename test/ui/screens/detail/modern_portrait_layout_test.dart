import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/ui/screens/detail/modern/modern_portrait_layout.dart';
import 'package:moonfin/util/device_hinge.dart';

void main() {
  const screen = Size(400, 800);

  tearDown(() => DeviceHinge.debugStatus = HingeStatus.unknown);

  Future<void> pumpLayout(WidgetTester tester) async {
    tester.view.physicalSize = screen;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => DeviceHingeScope(child: child!),
        home: const Scaffold(
          body: ModernPortraitLayout(
            backdrop: SizedBox.expand(key: Key('backdrop')),
            hero: Text('hero'),
            tabBar: null,
            tabContent: SizedBox(height: 50),
            topInset: 0,
          ),
        ),
      ),
    );
  }

  testWidgets('the backdrop fills the screen by default', (tester) async {
    await pumpLayout(tester);
    expect(tester.getRect(find.byKey(const Key('backdrop'))).height, 800);
  });

  testWidgets('half open, the backdrop stays above the fold', (tester) async {
    DeviceHinge.debugStatus = HingeStatus.partiallyOpen;
    await pumpLayout(tester);
    final backdrop = tester.getRect(find.byKey(const Key('backdrop')));
    expect(backdrop.bottom, lessThanOrEqualTo(400));
    expect(tester.getRect(find.text('hero')).top, greaterThan(400));
  });

  testWidgets('the layout follows the hinge as it changes', (tester) async {
    await pumpLayout(tester);
    DeviceHinge.debugStatus = HingeStatus.partiallyOpen;
    await tester.pump();
    final backdrop = tester.getRect(find.byKey(const Key('backdrop')));
    expect(backdrop.bottom, lessThanOrEqualTo(400));
  });
}
