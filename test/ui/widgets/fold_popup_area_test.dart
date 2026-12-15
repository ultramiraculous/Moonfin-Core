import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/ui/widgets/fold_popup_area.dart';
import 'package:moonfin/ui/widgets/overlay_sheet.dart';
import 'package:moonfin/util/device_hinge.dart';

void main() {
  const screen = Size(400, 800);

  setUp(() {
    DeviceHinge.debugStatus = HingeStatus.unknown;
  });
  tearDown(() {
    DeviceHinge.debugStatus = HingeStatus.unknown;
  });

  Future<void> pumpApp(WidgetTester tester) async {
    tester.view.physicalSize = screen;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) =>
            DeviceHingeScope(child: FoldPopupArea(child: child!)),
        home: Builder(
          builder: (context) => Column(
            children: [
              TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => const AlertDialog(content: Text('dialog')),
                ),
                child: const Text('open dialog'),
              ),
              TextButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  isScrollControlled: true,
                  builder: (_) =>
                      const SizedBox(height: 600, child: Text('sheet')),
                ),
                child: const Text('open sheet'),
              ),
              TextButton(
                onPressed: () => showFullWindowDialog<void>(
                  context: context,
                  pageBuilder: (_, _, _) =>
                      const SizedBox.expand(key: Key('full window')),
                ),
                child: const Text('open full window'),
              ),
              TextButton(
                onPressed: () => OverlaySheetController.show<void>(
                  context,
                  builder: (_) => const SizedBox(
                    width: 200,
                    height: 200,
                    child: Text('overlay'),
                  ),
                ),
                child: const Text('open overlay'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  testWidgets('dialogs stay centred on the whole screen by default', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.text('open dialog'));
    await tester.pumpAndSettle();
    final rect = tester.getRect(find.byType(AlertDialog));
    expect(rect.center.dy, moreOrLessEquals(screen.height / 2, epsilon: 1));
  });

  testWidgets('dialogs open below the fold when half open', (tester) async {
    DeviceHinge.debugStatus = HingeStatus.partiallyOpen;
    await pumpApp(tester);
    await tester.tap(find.text('open dialog'));
    await tester.pumpAndSettle();
    final rect = tester.getRect(find.byType(AlertDialog));
    expect(rect.top, greaterThanOrEqualTo(screen.height / 2));
  });

  testWidgets('sheets fit under the fold when half open', (tester) async {
    DeviceHinge.debugStatus = HingeStatus.partiallyOpen;
    await pumpApp(tester);
    await tester.tap(find.text('open sheet'));
    await tester.pumpAndSettle();
    final rect = tester.getRect(find.byType(BottomSheet));
    expect(rect.top, greaterThanOrEqualTo(screen.height / 2));
    expect(rect.bottom, screen.height);
  });

  testWidgets('popups move back when the hinge opens fully', (tester) async {
    DeviceHinge.debugStatus = HingeStatus.partiallyOpen;
    await pumpApp(tester);
    await tester.tap(find.text('open dialog'));
    await tester.pumpAndSettle();
    DeviceHinge.debugStatus = HingeStatus.fullyOpen;
    await tester.pumpAndSettle();
    final rect = tester.getRect(find.byType(AlertDialog));
    expect(rect.center.dy, moreOrLessEquals(screen.height / 2, epsilon: 1));
  });

  testWidgets('overlay sheets open below the fold when half open', (
    tester,
  ) async {
    DeviceHinge.debugStatus = HingeStatus.partiallyOpen;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await pumpApp(tester);
    await tester.tap(find.text('open overlay'));
    await tester.pumpAndSettle();
    final rect = tester.getRect(find.text('overlay'));
    expect(rect.top, greaterThanOrEqualTo(screen.height / 2));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('an overlay below survives the hinge opening half way', (
    tester,
  ) async {
    final entry = OverlayEntry(builder: (_) => const Text('page'));
    tester.view.physicalSize = screen;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, _) => DeviceHingeScope(
          child: FoldPopupArea(child: Overlay(initialEntries: [entry])),
        ),
      ),
    );
    DeviceHinge.debugStatus = HingeStatus.partiallyOpen;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('page'), findsOneWidget);
  });

  testWidgets('dialogs stay above a keyboard when half open', (tester) async {
    DeviceHinge.debugStatus = HingeStatus.partiallyOpen;
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await pumpApp(tester);
    await tester.tap(find.text('open dialog'));
    await tester.pumpAndSettle();
    final rect = tester.getRect(find.text('dialog'));
    expect(rect.bottom, lessThanOrEqualTo(screen.height - 300));
    expect(rect.top, lessThan(screen.height / 2));
  });

  testWidgets('full-window dialogs keep the whole window when half open', (
    tester,
  ) async {
    DeviceHinge.debugStatus = HingeStatus.partiallyOpen;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await pumpApp(tester);
    await tester.tap(find.text('open full window'));
    await tester.pumpAndSettle();
    final rect = tester.getRect(find.byKey(const Key('full window')));
    expect(rect.top, 0);
    expect(rect.height, screen.height);
    debugDefaultTargetPlatformOverride = null;
  });
}
