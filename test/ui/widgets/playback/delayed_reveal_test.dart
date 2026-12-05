import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/ui/widgets/playback/delayed_reveal.dart';

Widget _host(Widget child) =>
    Directionality(textDirection: TextDirection.ltr, child: child);

void main() {
  const delay = Duration(milliseconds: 750);

  testWidgets('stays hidden until the delay passes', (tester) async {
    await tester.pumpWidget(
      _host(const DelayedReveal(delay: delay, child: Text('Loading'))),
    );
    expect(find.text('Loading'), findsNothing);

    await tester.pump(const Duration(milliseconds: 700));
    expect(find.text('Loading'), findsNothing);

    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    expect(find.text('Loading'), findsOneWidget);
  });

  testWidgets('never shows when removed before the delay', (tester) async {
    await tester.pumpWidget(
      _host(const DelayedReveal(delay: delay, child: Text('Loading'))),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(_host(const SizedBox.shrink()));
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Loading'), findsNothing);
  });

  testWidgets('keeps its timer across rebuilds', (tester) async {
    for (var i = 0; i < 3; i++) {
      await tester.pumpWidget(
        _host(const DelayedReveal(delay: delay, child: Text('Loading'))),
      );
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(find.text('Loading'), findsOneWidget);
  });

  testWidgets('shows at once with no delay', (tester) async {
    await tester.pumpWidget(
      _host(
        const DelayedReveal(
          delay: Duration.zero,
          fadeDuration: Duration.zero,
          child: Text('Loading'),
        ),
      ),
    );
    expect(find.text('Loading'), findsOneWidget);
  });
}
