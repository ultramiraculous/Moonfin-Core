import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/auth/models/server.dart';
import 'package:moonfin/auth/repositories/server_repository.dart';
import 'package:moonfin/data/database/offline_database.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/models/download_quality.dart';
import 'package:moonfin/data/repositories/offline_repository.dart';
import 'package:moonfin/data/services/download_notification_service.dart';
import 'package:moonfin/data/services/download_service.dart';
import 'package:moonfin/data/services/storage_path_service.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeStoragePathService extends StoragePathService {
  _FakeStoragePathService(this.dir);
  final Directory dir;

  @override
  Future<Directory> getOfflineRoot() async => dir;
}

class _FakeServerRepository implements ServerRepository {
  @override
  Server? getServer(String id) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeNotifications extends DownloadNotificationService {
  @override
  Future<void> requestPermissionIfNeeded() async {}
}

Map<String, dynamic> _episodeData(String id) => {
  'Id': id,
  'Type': 'Episode',
  'Name': 'Pilot $id',
  'SeriesId': 'series',
  'SeasonId': 'season',
  'SeriesName': 'Show',
  'ParentIndexNumber': 1,
  'IndexNumber': int.parse(id.substring(2)),
  'MediaSources': [
    {'Id': id, 'Container': 'mkv', 'Size': 1024},
  ],
};

class _FakeItemsApi implements ItemsApi {
  @override
  Future<Map<String, dynamic>> getItem(
    String itemId, {
    String? mediaSourceId,
    String? fields,
  }) async => switch (itemId) {
    'series' => {'Id': itemId, 'Type': 'Series', 'Name': 'Show'},
    'season' => {'Id': itemId, 'Type': 'Season', 'Name': 'Season 1'},
    _ => _episodeData(itemId),
  };

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeClient implements MediaServerClient {
  _FakeClient(this.baseUrl);

  @override
  final String baseUrl;

  @override
  final ItemsApi itemsApi = _FakeItemsApi();

  @override
  final DeviceInfo deviceInfo = const DeviceInfo(
    id: 'device',
    name: 'Test',
    appName: 'Moonfin',
    appVersion: '1',
  );

  @override
  String? get accessToken => 'token';

  @override
  ServerType get serverType => ServerType.jellyfin;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late OfflineDatabase db;
  late OfflineRepository repo;
  late Directory root;
  late UserPreferences prefs;
  late HttpServer server;
  late String baseUrl;

  /// Trickles every file until completed.
  Completer<void>? hold;
  var failing = false;
  final requested = <String>[];
  final services = <DownloadService>[];

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    hold = null;
    failing = false;
    requested.clear();
    SharedPreferences.setMockInitialValues(const {});
    final store = PreferenceStore();
    await store.init();
    prefs = UserPreferences(store);
    root = await Directory.systemTemp.createTemp('moonfin_redownload');
    db = OfflineDatabase(DatabaseConnection(NativeDatabase.memory()));
    repo = OfflineRepository(db);
    GetIt.instance
      ..registerSingleton<UserPreferences>(prefs)
      ..registerSingleton<StoragePathService>(_FakeStoragePathService(root))
      ..registerSingleton<ServerRepository>(_FakeServerRepository())
      ..registerSingleton<OfflineRepository>(repo);

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final path = request.uri.path;
      final response = request.response;
      if (failing || !path.contains('/ep')) {
        response.statusCode = 404;
        await response.close();
        return;
      }
      requested.add(path);
      response.bufferOutput = false;
      final transcoded = path.contains('stream');
      response.headers.contentType = ContentType(
        'video',
        transcoded ? 'mp4' : 'x-matroska',
      );
      try {
        response.add(
          transcoded
              ? [0, 0, 0, 24, ...ascii.encode('ftypisom')]
              : const [0x1A, 0x45, 0xDF, 0xA3],
        );
        while (hold != null && !hold!.isCompleted) {
          response.add(const [1]);
          await response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        response.add(List.filled(1024, 1));
        await response.close();
      } catch (_) {
        // The app hung up on a cancelled download.
      }
    });
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    if (hold case final gate? when !gate.isCompleted) gate.complete();
    for (final service in services) {
      service.dispose();
    }
    services.clear();
    await server.close(force: true);
    await pumpEventQueue();
    await GetIt.instance.reset();
    await db.close();
    await root.delete(recursive: true);
  });

  DownloadService launch() {
    final service = DownloadService(
      _FakeClient(baseUrl),
      _FakeNotifications(),
      userId: 'user',
    );
    services.add(service);
    return service;
  }

  AggregatedItem episode(String id) =>
      AggregatedItem(id: id, serverId: baseUrl, rawData: _episodeData(id));

  AggregatedItem series() => AggregatedItem(
    id: 'series',
    serverId: baseUrl,
    rawData: const {'Id': 'series', 'Type': 'Series', 'Name': 'Show'},
  );

  Future<void> waitFor(FutureOr<bool> Function() condition) async {
    for (var attempt = 0; attempt < 300; attempt++) {
      if (await condition()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('Condition was not met in time.');
  }

  List<String> mediaFiles() => [
    for (final entity
        in Directory('${root.path}/TV').existsSync()
            ? Directory('${root.path}/TV').listSync(recursive: true)
            : const <FileSystemEntity>[])
      if (entity is File) p.basename(entity.path),
  ]..sort();

  Future<List<QueuedDownload>> queue() =>
      repo.getQueuedDownloads(serverId: baseUrl, userId: 'user');

  /// A finished original of ep1, its follow-up work included.
  Future<DownloadedItem> downloaded(DownloadService service) async {
    await service.downloadItem(episode('ep1'));
    await waitFor(() async => await repo.getItem('season') != null);
    final row = (await repo.getItem('ep1'))!;
    expect(row.downloadStatus, 2);
    expect(File(row.localFilePath!).existsSync(), isTrue);
    return row;
  }

  group('downloading an item again', () {
    test('keeps the finished copy when it fails', () async {
      final service = launch();
      final before = await downloaded(service);

      failing = true;
      await service.downloadItem(
        episode('ep1'),
        quality: DownloadQuality.medium720p,
      );

      expect(service.activeDownloads['ep1']?.error, isNotNull);
      expect(await repo.getItem('ep1'), before);
      expect(mediaFiles(), ['S01E01 - Pilot ep1.mkv']);
      expect((await queue()).single.status, QueuedDownloadStatus.failed);
    });

    test('keeps the finished copy when it is cancelled', () async {
      final service = launch();
      final before = await downloaded(service);

      hold = Completer();
      requested.clear();
      final again = service.downloadItem(episode('ep1'));
      await waitFor(() => requested.isNotEmpty);
      expect(await repo.isAvailableOffline('ep1'), isTrue);
      service.cancelDownload('ep1');
      await again;

      expect(await repo.getItem('ep1'), before);
      expect(mediaFiles(), ['S01E01 - Pilot ep1.mkv']);
      expect(service.activeDownloads, isEmpty);
    });

    test('replaces the finished copy once the new file is in', () async {
      final service = launch();
      final before = await downloaded(service);
      final oldSubtitle = File(
        p.join(
          p.dirname(before.localFilePath!),
          'S01E01 - Pilot ep1_sub_2.srt',
        ),
      )..writeAsStringSync('old');
      await repo.updatePlaybackPosition('ep1', 42);
      await repo.patchUserData('ep1', {'Played': true});

      await service.downloadItem(
        episode('ep1'),
        quality: DownloadQuality.high1080p,
      );

      expect(service.activeDownloads['ep1']?.error, isNull);
      final after = (await repo.getItem('ep1'))!;
      expect(after.downloadStatus, 2);
      expect(after.qualityPreset, DownloadQuality.high1080p.name);
      expect(after.localFilePath, isNot(before.localFilePath));
      expect(after.playbackPositionTicks, 42);
      expect(after.progressSynced, isFalse);
      expect(after.parsedMetadata['MediaSources'], isNotEmpty);
      expect(after.parsedMetadata['UserData'], {'Played': true});
      expect(oldSubtitle.existsSync(), isFalse);
      expect(mediaFiles(), [p.basename(after.localFilePath!)]);
      expect(await queue(), isEmpty);
    });

    /// What a killed app leaves of a second download of ep1.
    Future<DownloadedItem> leaveStarted(DownloadQuality quality) async {
      final row = await downloaded(launch());
      await repo.saveQueuedDownloads([
        QueuedDownloadsCompanion.insert(
          itemId: 'ep1',
          serverId: baseUrl,
          userId: 'user',
          metadataJson: jsonEncode(_episodeData('ep1')),
          qualityPreset: quality.name,
          downloadSource: 'manual',
          status: QueuedDownloadStatus.started,
        ),
      ]);
      return row;
    }

    test('starts over after the app was closed', () async {
      final before = await leaveStarted(DownloadQuality.original);
      await prefs.set(UserPreferences.downloadConcurrentCount, 1);
      hold = Completer();
      final service = launch();
      await service.recoverIncompleteDownloads();

      expect(service.inFlightItemIds, {'ep1'});
      expect(await repo.getItem('ep1'), before);
      expect(File(before.localFilePath!).existsSync(), isTrue);
    });

    test('is listed as failed when a transcode was cut off', () async {
      final before = await leaveStarted(DownloadQuality.medium720p);
      final service = launch();
      await service.recoverIncompleteDownloads();

      expect(service.activeDownloads['ep1']?.error, startsWith('Interrupted.'));
      expect(await repo.getItem('ep1'), before);
    });
  });

  group('deleting a show', () {
    test('stops its running and waiting downloads', () async {
      await prefs.set(UserPreferences.downloadConcurrentCount, 1);
      final service = launch();
      await downloaded(service);

      hold = Completer();
      requested.clear();
      unawaited(service.downloadItems([episode('ep2'), episode('ep3')]));
      await waitFor(() => requested.isNotEmpty);

      expect(await service.deleteDownloadedFiles(series()), isTrue);
      hold!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(service.activeDownloads, isEmpty);
      expect(await repo.getItems(), isEmpty);
      expect(await queue(), isEmpty);
      expect(mediaFiles(), isEmpty);
      expect(requested.where((path) => path.contains('ep3')), isEmpty);
    });

    test('leaves other downloads running', () async {
      final service = launch();
      hold = Completer();
      final other = service.downloadItem(
        AggregatedItem(
          id: 'ep9',
          serverId: baseUrl,
          rawData: {..._episodeData('ep9'), 'SeriesId': 'other'},
        ),
      );
      await waitFor(() => requested.isNotEmpty);

      await service.deleteDownloadedFiles(series());
      expect(service.inFlightItemIds, {'ep9'});
      hold!.complete();
      await other;
    });
  });
}
