import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/data/database/offline_database.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/models/download_quality.dart';
import 'package:moonfin/data/models/download_source.dart';
import 'package:moonfin/data/repositories/offline_repository.dart';
import 'package:moonfin/data/services/connectivity_service.dart';
import 'package:moonfin/data/services/download_notification_service.dart';
import 'package:moonfin/data/services/download_service.dart';
import 'package:moonfin/data/services/storage_path_service.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _server = 'http://127.0.0.1:1';

class _FakeStoragePathService extends StoragePathService {
  _FakeStoragePathService(this.dir);
  final Directory dir;

  @override
  Future<Directory> getOfflineRoot() async => dir;
}

/// Parks every item fetch, so each started download stays in preparation.
class _ParkedItemsApi implements ItemsApi {
  final List<String> requested = [];
  final Map<String, Completer<Map<String, dynamic>>> _parked = {};

  @override
  Future<Map<String, dynamic>> getItem(
    String itemId, {
    String? mediaSourceId,
    String? fields,
  }) {
    requested.add(itemId);
    return (_parked[itemId] = Completer()).future;
  }

  void fail(String itemId) =>
      _parked.remove(itemId)!.completeError(StateError('refused'));

  void failAll() => _parked.keys.toList().forEach(fail);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeClient implements MediaServerClient {
  _FakeClient(this.itemsApi);

  @override
  final ItemsApi itemsApi;

  @override
  String get baseUrl => _server;

  @override
  ServerType get serverType => ServerType.jellyfin;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeConnectivity extends ConnectivityService {
  bool reachable = false;

  @override
  bool get canReachServer => reachable;

  @override
  Future<void> recheckNow({Duration? budget}) async {}

  void reconnect() {
    reachable = true;
    notifyListeners();
  }
}

void main() {
  late OfflineDatabase db;
  late OfflineRepository repo;
  late Directory tempDir;
  late UserPreferences prefs;
  final services = <(DownloadService, _ParkedItemsApi)>[];

  AggregatedItem episode(int number) => AggregatedItem(
    id: 'ep-$number',
    serverId: _server,
    rawData: {
      'Id': 'ep-$number',
      'Type': 'Episode',
      'Name': 'Episode $number',
      'SeriesName': 'Show',
      'IndexNumber': number,
    },
  );

  /// A service as the app builds it at launch, without tearing down the one
  /// before it, the way a killed app leaves things.
  (DownloadService, _ParkedItemsApi) launch({String userId = 'user-a'}) {
    final api = _ParkedItemsApi();
    final service = DownloadService(
      _FakeClient(api),
      DownloadNotificationService(),
      userId: userId,
    );
    services.add((service, api));
    return (service, api);
  }

  Future<List<String>> saved({String userId = 'user-a'}) async => [
    for (final row in await repo.getQueuedDownloads(
      serverId: _server,
      userId: userId,
    ))
      row.itemId,
  ];

  Future<void> waitFor(FutureOr<bool> Function() condition) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      if (await condition()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('Condition was not met in time.');
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(const {});
    final store = PreferenceStore();
    await store.init();
    prefs = UserPreferences(store);
    await prefs.set(UserPreferences.downloadConcurrentCount, 1);
    tempDir = await Directory.systemTemp.createTemp('moonfin_queue_test');
    db = OfflineDatabase(DatabaseConnection(NativeDatabase.memory()));
    repo = OfflineRepository(db);
    GetIt.instance
      ..registerSingleton<UserPreferences>(prefs)
      ..registerSingleton<StoragePathService>(_FakeStoragePathService(tempDir))
      ..registerSingleton<OfflineRepository>(repo);
  });

  tearDown(() async {
    for (final (service, api) in services) {
      service.dispose();
      api.failAll();
    }
    services.clear();
    await pumpEventQueue();
    await GetIt.instance.reset();
    await db.close();
    await tempDir.delete(recursive: true);
  });

  test('a relaunch brings back the queue in order and starts it', () async {
    final (before, _) = launch();
    unawaited(
      before.downloadItems(
        [for (var i = 1; i <= 4; i++) episode(i)],
        quality: DownloadQuality.medium720p,
        source: DownloadSource.auto,
      ),
    );
    await waitFor(() async => (await saved()).length == 4);

    final (after, api) = launch();
    await after.recoverIncompleteDownloads();

    expect(after.activeDownloads.keys, ['ep-1', 'ep-2', 'ep-3', 'ep-4']);
    expect(after.activeDownloads.values.every((d) => d.isQueued), isTrue);
    expect(after.activeDownloads['ep-4']?.fileName, 'Episode 4');
    expect(after.activeDownloads['ep-4']?.quality, DownloadQuality.medium720p);
    expect(after.sourceOf('ep-4'), DownloadSource.auto);
    await waitFor(() => api.requested.isNotEmpty);
    expect(api.requested, ['ep-1']);
  });

  test('keeps the version and audio track that were picked', () async {
    final (service, _) = launch();
    unawaited(
      service.downloadItem(
        episode(1),
        mediaSourceId: 'source-1',
        audioStreamIndex: 2,
      ),
    );
    await waitFor(() async => (await saved()).isNotEmpty);

    final row = (await repo.getQueuedDownloads(
      serverId: _server,
      userId: 'user-a',
    )).single;
    expect(row.mediaSourceId, 'source-1');
    expect(row.audioStreamIndex, 2);
  });

  test('a restored batch still belongs to the page that started it', () async {
    final (before, _) = launch();
    unawaited(
      before.downloadItems([episode(1), episode(2)], ownerId: 'season-1'),
    );
    await waitFor(() async => (await saved()).length == 2);

    final (after, _) = launch();
    await after.recoverIncompleteDownloads();
    expect(after.batchProgressFor('season-1')?.total, 2);

    after.cancelBatch('season-1');
    expect(after.batchProgressFor('season-1'), isNull);
    expect(after.totalQueued, 0);
    await waitFor(() async => (await saved()).isEmpty);
  });

  test('a cancelled download does not come back', () async {
    final (service, _) = launch();
    unawaited(service.downloadItems([episode(1), episode(2), episode(3)]));
    await waitFor(() async => (await saved()).length == 3);

    service.cancelDownload('ep-3');
    await waitFor(() async => (await saved()).length == 2);
    expect(await saved(), ['ep-1', 'ep-2']);

    service.cancelAll();
    await waitFor(() async => (await saved()).isEmpty);
  });

  test('a failed download is listed after a relaunch and can retry', () async {
    final (before, beforeApi) = launch();
    unawaited(
      before.downloadItem(episode(1), quality: DownloadQuality.low480p),
    );
    await waitFor(() => beforeApi.requested.isNotEmpty);
    beforeApi.fail('ep-1');
    await waitFor(() => before.activeDownloads['ep-1']?.error != null);
    before.cancelAll();
    await pumpEventQueue();

    final (after, api) = launch();
    await after.recoverIncompleteDownloads();
    expect(after.activeDownloads['ep-1']?.error, contains('refused'));
    expect(api.requested, isEmpty);

    expect(await after.retryDownload('ep-1'), isTrue);
    await waitFor(() => api.requested.isNotEmpty);
    expect(after.activeDownloads['ep-1']?.error, isNull);
    expect(after.activeDownloads['ep-1']?.quality, DownloadQuality.low480p);
  });

  test('a dismissed failure is gone for good', () async {
    final (service, api) = launch();
    unawaited(service.downloadItem(episode(1)));
    await waitFor(() => api.requested.isNotEmpty);
    api.fail('ep-1');
    await waitFor(() => service.activeDownloads['ep-1']?.error != null);

    await service.dismissFailedDownload('ep-1');
    expect(service.activeDownloads, isEmpty);
    await waitFor(() async => (await saved()).isEmpty);
  });

  group('a transfer cut off by the app closing', () {
    /// What a killed app leaves for a transfer that had started.
    Future<void> leaveStarted(DownloadQuality quality) async {
      final (before, api) = launch();
      unawaited(before.downloadItem(episode(1), quality: quality));
      await waitFor(() async => (await saved()).isNotEmpty);
      await waitFor(() => api.requested.isNotEmpty);
      await repo.updateQueuedDownload(
        serverId: _server,
        userId: 'user-a',
        itemId: 'ep-1',
        status: QueuedDownloadStatus.started,
      );
      await repo.upsertItem(
        DownloadedItemsCompanion.insert(
          itemId: 'ep-1',
          serverId: _server,
          type: 'Episode',
          name: 'Episode 1',
          metadataJson: '{}',
          downloadStatus: 1,
          qualityPreset: Value(quality.name),
        ),
      );
    }

    test('starts again when it was the original file', () async {
      await leaveStarted(DownloadQuality.original);
      final (after, api) = launch();
      await after.recoverIncompleteDownloads();
      expect(after.activeDownloads['ep-1']?.isQueued, isTrue);
      await waitFor(() => api.requested.isNotEmpty);
    });

    test('is listed as failed when it was a transcode', () async {
      await leaveStarted(DownloadQuality.medium720p);
      final (after, api) = launch();
      await after.recoverIncompleteDownloads();
      expect(
        after.activeDownloads['ep-1']?.error,
        startsWith('Interrupted.'),
      );
      expect(api.requested, isEmpty);
    });

    test('is dropped when it finished after all', () async {
      await leaveStarted(DownloadQuality.original);
      await repo.completeDownload('ep-1', path: '/ep-1.mkv', fileSize: 1);
      final (after, _) = launch();
      await after.recoverIncompleteDownloads();
      expect(after.activeDownloads, isEmpty);
      await waitFor(() async => (await saved()).isEmpty);
    });
  });

  test('switching account keeps each queue for its own account', () async {
    final (first, api) = launch();
    unawaited(first.downloadItems([episode(1), episode(2)]));
    await waitFor(() => api.requested.isNotEmpty);
    await waitFor(() async => (await saved()).length == 2);

    first.detachFromGlobalState();
    api.fail('ep-1');
    await pumpEventQueue();
    expect(api.requested, ['ep-1'], reason: 'the replaced queue stops');

    final (other, _) = launch(userId: 'user-b');
    await other.recoverIncompleteDownloads();
    expect(other.activeDownloads, isEmpty);

    final (back, _) = launch();
    await back.recoverIncompleteDownloads();
    expect(back.activeDownloads.keys, ['ep-1', 'ep-2']);
  });

  test('a restored queue waits until the server answers', () async {
    final connectivity = _FakeConnectivity();
    GetIt.instance.registerSingleton<ConnectivityService>(connectivity);
    final (before, _) = launch();
    unawaited(before.downloadItems([episode(1), episode(2)]));
    await waitFor(() async => (await saved()).length == 2);

    final (after, api) = launch();
    await after.recoverIncompleteDownloads();
    await pumpEventQueue();
    expect(after.activeDownloads.length, 2);
    expect(api.requested, isEmpty);

    connectivity.reconnect();
    await waitFor(() => api.requested.isNotEmpty);
    expect(api.requested, ['ep-1']);
  });

  test('a headless launch leaves the queue to the app', () async {
    final (before, _) = launch();
    unawaited(before.downloadItem(episode(1)));
    await waitFor(() async => (await saved()).isNotEmpty);

    final (headless, _) = launch();
    await headless.recoverIncompleteDownloads(restoreQueue: false);
    expect(headless.activeDownloads, isEmpty);
    expect(await saved(), ['ep-1']);
  });

  test('a database from before the saved queue gains its table', () async {
    final file = File('${tempDir.path}/old.db');
    final old = OfflineDatabase(DatabaseConnection(NativeDatabase(file)));
    await old.customStatement('DROP TABLE queued_downloads');
    await old.customStatement('PRAGMA user_version = 2');
    await old.close();

    final upgraded = OfflineDatabase(DatabaseConnection(NativeDatabase(file)));
    addTearDown(upgraded.close);
    expect(
      await OfflineRepository(
        upgraded,
      ).getQueuedDownloads(serverId: _server, userId: 'user-a'),
      isEmpty,
    );
  });
}
