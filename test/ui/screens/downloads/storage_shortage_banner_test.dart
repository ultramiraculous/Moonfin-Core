import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin/data/services/download_service.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/ui/screens/downloads/widgets/storage_shortage_banner.dart';

class _FakeDownloadService extends ChangeNotifier implements DownloadService {
  @override
  ({int count, DownloadWait reason})? storageShortage;

  void set(int count, DownloadWait reason) {
    storageShortage = (count: count, reason: reason);
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  tearDown(GetIt.instance.reset);

  testWidgets('appears with the shortage and offers what can help', (
    tester,
  ) async {
    final service = _FakeDownloadService();
    GetIt.instance.registerSingleton<DownloadService>(service);
    final tapped = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: StorageShortageBanner(
            onChangeLimit: () => tapped.add('limit'),
            onFreeUpSpace: () => tapped.add('free'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Text), findsNothing);

    service.set(6, DownloadWait.storageLimit);
    await tester.pumpAndSettle();
    expect(find.text('Storage limit reached'), findsOneWidget);
    expect(find.text('6 downloads are waiting for space'), findsOneWidget);
    await tester.tap(find.text('Change limit'));
    await tester.tap(find.text('Free up space'));
    expect(tapped, ['limit', 'free']);

    // Raising the limit doesn't help a full device.
    service.set(1, DownloadWait.deviceStorage);
    await tester.pumpAndSettle();
    expect(find.text('Not enough storage'), findsOneWidget);
    expect(find.text('1 download is waiting for space'), findsOneWidget);
    expect(find.text('Change limit'), findsNothing);
  });
}
