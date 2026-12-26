import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin/data/models/download_source.dart';
import 'package:moonfin/data/services/download_service.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/ui/screens/downloads/widgets/active_downloads_tab.dart';
import 'package:moonfin/util/platform_detection.dart';

class _FakeDownloadService extends ChangeNotifier implements DownloadService {
  _FakeDownloadService(List<DownloadProgress> downloads)
    : activeDownloads = {for (final d in downloads) d.itemId: d};

  @override
  final Map<String, DownloadProgress> activeDownloads;
  final List<String> retried = [];
  final List<String> dismissed = [];

  final Map<String, DownloadWait> waits = {};

  @override
  DownloadWait? waitReasonFor(String itemId) => waits[itemId];

  @override
  bool get isBatchDownloading => false;

  @override
  DownloadSource sourceOf(String itemId) => DownloadSource.manual;

  @override
  Future<bool> retryDownload(String itemId) async {
    retried.add(itemId);
    return true;
  }

  @override
  Future<void> dismissFailedDownload(String itemId) async =>
      dismissed.add(itemId);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  tearDown(() async {
    PlatformDetection.setTvMode(false);
    await GetIt.instance.reset();
  });

  DownloadProgress failed(String id) => DownloadProgress(
    itemId: id,
    fileName: 'Episode $id',
    error: 'Server went away',
  );

  Future<_FakeDownloadService> pumpTab(
    WidgetTester tester,
    List<DownloadProgress> downloads, {
    Map<String, DownloadWait> waits = const {},
  }) async {
    final service = _FakeDownloadService(downloads)..waits.addAll(waits);
    GetIt.instance.registerSingleton<DownloadService>(service);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: ActiveDownloadsTab()),
      ),
    );
    await tester.pumpAndSettle();
    return service;
  }

  testWidgets('a failed download says why and can be retried or dismissed', (
    tester,
  ) async {
    final service = await pumpTab(tester, [failed('1')]);

    expect(find.text('Episode 1'), findsOneWidget);
    expect(find.text('Server went away'), findsOneWidget);
    expect(find.text('Cancel'), findsNothing);

    await tester.tap(find.byIcon(Icons.refresh));
    await tester.tap(find.byIcon(Icons.close));
    expect(service.retried, ['1']);
    expect(service.dismissed, ['1']);
  });

  testWidgets('Retry all retries every failed download', (tester) async {
    final service = await pumpTab(tester, [
      failed('1'),
      const DownloadProgress(
        itemId: '2',
        fileName: 'Episode 2',
        isQueued: true,
      ),
      failed('3'),
    ]);

    expect(find.text('Cancel'), findsOneWidget);
    await tester.tap(find.text('Retry all'));
    expect(service.retried, ['1', '3']);
  });

  testWidgets('a queued download says what it is waiting for', (tester) async {
    DownloadProgress queued(String id) =>
        DownloadProgress(itemId: id, fileName: 'Episode $id', isQueued: true);
    await pumpTab(
      tester,
      [for (final id in ['1', '2', '3', '4']) queued(id)],
      waits: {
        '1': DownloadWait.storageLimit,
        '2': DownloadWait.server,
        '3': DownloadWait.wifi,
      },
    );

    expect(find.text('Waiting for space'), findsOneWidget);
    expect(find.text('Waiting for the server'), findsOneWidget);
    expect(find.text('Waiting for WiFi'), findsOneWidget);
    expect(find.text('Queued'), findsOneWidget);
  });

  testWidgets('a remote gets the same choices from a dialog', (tester) async {
    PlatformDetection.setTvMode(true);
    final service = await pumpTab(tester, [failed('1')]);

    await tester.tap(find.text('Episode 1'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Dismiss'));
    await tester.pumpAndSettle();
    expect(service.dismissed, ['1']);
    expect(find.byType(AlertDialog), findsNothing);
  });
}
