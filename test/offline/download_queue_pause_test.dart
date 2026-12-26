import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:dio/dio.dart' show DioException, RequestOptions, Response;
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/data/database/offline_database.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/repositories/offline_repository.dart';
import 'package:moonfin/data/services/connectivity_service.dart';
import 'package:moonfin/data/services/download_notification_service.dart';
import 'package:moonfin/data/services/download_service.dart';
import 'package:moonfin/data/services/storage_path_service.dart';
import 'package:moonfin/platform/device_storage.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _server = 'http://127.0.0.1:1';
const _mb = 1024 * 1024;

class _FakeStoragePathService extends StoragePathService {
  _FakeStoragePathService(this.dir);
  final Directory dir;

  @override
  Future<Directory> getOfflineRoot() async => dir;
}

class _FakeNotifications extends DownloadNotificationService {
  final List<String> waiting = [];

  @override
  Future<void> showWaitingForSpace(String title, String body) async =>
      waiting.add(body);
}

/// Answers each item fetch with its size, or fails it with [error].
class _SizedItemsApi implements ItemsApi {
  _SizedItemsApi(this.sizes);
  final Map<String, int> sizes;
  final List<String> requested = [];
  Object? error;
  void Function()? onRequest;

  /// Items whose fetch never answers, so they stay in preparation.
  final Set<String> parked = {};

  /// Keeps what fits from getting past its storage check.
  bool holdAdmitted = false;

  @override
  Future<List<Map<String, dynamic>>> getMediaSegments(String itemId) async {
    if (holdAdmitted) await Completer<void>().future;
    return const [];
  }

  @override
  Future<Map<String, dynamic>> getItem(
    String itemId, {
    String? mediaSourceId,
    String? fields,
  }) async {
    requested.add(itemId);
    onRequest?.call();
    if (parked.contains(itemId)) await Completer<void>().future;
    if (error != null) throw error!;
    return {
      'Id': itemId,
      'Type': 'Episode',
      'Name': itemId,
      'MediaType': 'Video',
      'MediaSources': [
        {'Id': itemId, 'Container': 'mkv', 'Size': sizes[itemId]},
      ],
    };
  }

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
  bool reachable = true;

  /// What the next check finds.
  bool answers = true;

  @override
  bool get canReachServer => reachable;

  @override
  Future<void> recheckNow({Duration? budget}) async => set(answers);

  void set(bool value) {
    reachable = answers = value;
    notifyListeners();
  }
}

class _FakeNetwork extends ConnectivityPlatform
    with MockPlatformInterfaceMixin {
  List<ConnectivityResult> links = [ConnectivityResult.wifi];

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => links;

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      const Stream.empty();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late OfflineDatabase db;
  late OfflineRepository repo;
  late Directory tempDir;
  late UserPreferences prefs;
  late _FakeConnectivity connectivity;
  late _FakeNetwork network;
  late _FakeNotifications notifications;
  late _SizedItemsApi api;
  late DownloadService service;
  int? freeBytes;

  AggregatedItem item(String id) => AggregatedItem(
    id: id,
    serverId: _server,
    rawData: {'Id': id, 'Type': 'Episode', 'Name': id},
  );

  DownloadService launch() =>
      DownloadService(_FakeClient(api), notifications, userId: 'user');

  Future<List<QueuedDownload>> saved() =>
      repo.getQueuedDownloads(serverId: _server, userId: 'user');

  /// Saves a finished download of [bytes].
  Future<void> keep(String id, int bytes) => repo.upsertItem(
    DownloadedItemsCompanion.insert(
      itemId: id,
      serverId: _server,
      type: 'Movie',
      name: id,
      metadataJson: '{}',
      downloadStatus: 2,
      fileSizeBytes: Value(bytes),
    ),
  );

  Future<void> waitFor(FutureOr<bool> Function() condition) async {
    for (var attempt = 0; attempt < 200; attempt++) {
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
    tempDir = await Directory.systemTemp.createTemp('moonfin_pause_test');
    db = OfflineDatabase(DatabaseConnection(NativeDatabase.memory()));
    repo = OfflineRepository(db);
    connectivity = _FakeConnectivity();
    ConnectivityPlatform.instance = network = _FakeNetwork();
    notifications = _FakeNotifications();
    freeBytes = 100 * 1024 * _mb;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel(DeviceStorage.channelName),
          (_) async => freeBytes,
        );
    GetIt.instance
      ..registerSingleton<UserPreferences>(prefs)
      ..registerSingleton<StoragePathService>(_FakeStoragePathService(tempDir))
      ..registerSingleton<ConnectivityService>(connectivity)
      ..registerSingleton<OfflineRepository>(repo);
    api = _SizedItemsApi({
      for (var i = 1; i <= 4; i++) 'big-$i': 600 * _mb,
      'small': 100 * _mb,
    });
    service = launch();
  });

  tearDown(() async {
    service.dispose();
    await pumpEventQueue();
    await GetIt.instance.reset();
    await db.close();
    await tempDir.delete(recursive: true);
  });

  group('storage', () {
    setUp(() async {
      await prefs.set(UserPreferences.downloadStorageLimitMb, 1024);
      await keep('kept', 800 * _mb);
    });

    test('what does not fit waits, and smaller items go on', () async {
      api.parked.add('small');
      unawaited(
        service.downloadItems([item('big-1'), item('big-2'), item('small')]),
      );
      await waitFor(() => api.requested.contains('small'));

      expect(service.waitReasonFor('big-1'), DownloadWait.storageLimit);
      expect(service.waitReasonFor('big-2'), DownloadWait.storageLimit);
      expect(service.waitReasonFor('small'), isNull);
      expect(service.storageShortage?.count, 2);
      expect(service.activeDownloads['big-1']?.error, isNull);
      expect(service.activeDownloads['big-1']?.isQueued, isTrue);
    });

    test('says so once for the whole queue', () async {
      final errors = <String>[];
      final sub = DownloadService.errors.listen(errors.add);
      addTearDown(sub.cancel);
      unawaited(
        service.downloadItems([for (var i = 1; i <= 4; i++) item('big-$i')]),
      );
      await waitFor(() => notifications.waiting.isNotEmpty);
      await pumpEventQueue();
      expect(notifications.waiting, ['4 downloads are waiting for space']);
      expect(errors, isEmpty);
    });

    test('says so in the app while it is open', () async {
      final binding = TestWidgetsFlutterBinding.instance;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      addTearDown(binding.resetInternalState);
      final errors = <String>[];
      final sub = DownloadService.errors.listen(errors.add);
      addTearDown(sub.cancel);
      unawaited(service.downloadItems([item('big-1'), item('big-2')]));
      await waitFor(() => errors.isNotEmpty);
      await pumpEventQueue();
      expect(errors, [
        'Storage limit reached. 2 downloads are waiting for space',
      ]);
      expect(notifications.waiting, isEmpty);
    });

    test('does not say it again after a relaunch', () async {
      unawaited(service.downloadItem(item('big-1')));
      await waitFor(
        () async => (await saved()).singleOrNull?.errorMessage != null,
      );
      service.detachFromGlobalState();

      service = launch();
      await service.recoverIncompleteDownloads();
      await waitFor(() => service.storageShortage != null);
      await pumpEventQueue();
      expect(notifications.waiting, hasLength(1));
    });

    test('starts in order once a delete makes room', () async {
      unawaited(service.downloadItems([item('big-1'), item('big-2')]));
      await waitFor(() => service.storageShortage?.count == 2);
      api.requested.clear();
      api.parked.add('big-1');

      await repo.deleteItem('kept');
      await waitFor(() => api.requested.isNotEmpty);
      expect(api.requested, ['big-1']);
      expect(service.waitReasonFor('big-2'), DownloadWait.storageLimit);
    });

    group('replacing a saved copy', () {
      setUp(() async {
        // 224 MB are left under the limit, and big-1 takes 600 MB.
        final file = File('${tempDir.path}/big-1.mkv')..writeAsStringSync('x');
        await repo.deleteItem('kept');
        await keep('kept', 200 * _mb);
        await keep('big-1', 600 * _mb);
        await repo.setLocalFilePath('big-1', file.path);
        api.holdAdmitted = true;
      });

      Future<void> settle() async {
        await waitFor(() => api.requested.isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }

      test('counts only the difference toward the limit', () async {
        api.sizes['big-1'] = 800 * _mb;
        unawaited(service.downloadItem(item('big-1')));
        await settle();
        expect(service.waitReasonFor('big-1'), isNull);
        expect(service.activeDownloads['big-1']?.error, isNull);
      });

      test('waits when the difference is over the limit', () async {
        api.sizes['big-1'] = 900 * _mb;
        unawaited(service.downloadItem(item('big-1')));
        await waitFor(() => service.storageShortage != null);
        expect(service.waitReasonFor('big-1'), DownloadWait.storageLimit);
      });

      test('can shrink a copy that is over the limit', () async {
        await prefs.set(UserPreferences.downloadStorageLimitMb, 512);
        api.sizes['big-1'] = 500 * _mb;
        unawaited(service.downloadItem(item('big-1')));
        await settle();
        expect(service.waitReasonFor('big-1'), isNull);
        expect(service.activeDownloads['big-1']?.error, isNull);
      });

      test('still needs room on the device for both copies', () async {
        api.sizes['big-1'] = 500 * _mb;
        freeBytes = 900 * _mb;
        unawaited(service.downloadItem(item('big-1')));
        await waitFor(() => service.storageShortage != null);
        expect(service.waitReasonFor('big-1'), DownloadWait.deviceStorage);

        api.requested.clear();
        freeBytes = 1200 * _mb;
        await prefs.set(UserPreferences.downloadStorageLimitMb, 2048);
        await waitFor(() => api.requested.isNotEmpty);
        expect(api.requested, ['big-1']);
      });
    });

    test('starts once the limit is raised', () async {
      unawaited(service.downloadItem(item('big-1')));
      await waitFor(() => service.storageShortage != null);
      api.requested.clear();
      api.parked.add('big-1');

      await prefs.set(UserPreferences.downloadStorageLimitMb, 4096);
      await waitFor(() => api.requested.isNotEmpty);
      expect(service.storageShortage, isNull);
    });

    test('downloads starting together share the space', () async {
      await prefs.set(UserPreferences.downloadConcurrentCount, 2);
      await repo.deleteItem('kept');
      api.holdAdmitted = true;
      unawaited(service.downloadItems([item('big-1'), item('big-2')]));
      await waitFor(() => service.storageShortage != null);
      expect(service.waitReasonFor('big-1'), isNull);
      expect(service.waitReasonFor('big-2'), DownloadWait.storageLimit);
    });

    test('a waiting download can be cancelled', () async {
      unawaited(service.downloadItem(item('big-1')));
      await waitFor(() => service.storageShortage != null);
      service.cancelDownload('big-1');
      expect(service.storageShortage, isNull);
      expect(service.activeDownloads, isEmpty);
      await waitFor(() async => (await saved()).isEmpty);
    });
  });

  test('names the device when it is the device that is full', () async {
    freeBytes = 700 * _mb;
    unawaited(service.downloadItem(item('big-1')));
    await waitFor(() => service.storageShortage != null);
    expect(service.storageShortage?.reason, DownloadWait.deviceStorage);
  });

  test('a disk that fills up during a transfer waits for more room', () async {
    api.error = const FileSystemException(
      'write failed',
      '',
      OSError('No space left on device', 28),
    );
    unawaited(service.downloadItem(item('big-1')));
    await waitFor(() => service.storageShortage != null);
    api.requested.clear();

    // The estimate would fit, but what was free before wasn't enough.
    await prefs.set(UserPreferences.downloadWifiOnly, true);
    await pumpEventQueue();
    expect(api.requested, isEmpty);

    api.error = null;
    api.parked.add('big-1');
    freeBytes = freeBytes! + 1024 * _mb;
    await prefs.set(UserPreferences.downloadWifiOnly, false);
    await waitFor(() => api.requested.isNotEmpty);
  });

  test("a full disk on the server doesn't wait for space here", () async {
    final request = RequestOptions(path: '/Items/big-1/Download');
    api.error = DioException.badResponse(
      statusCode: 500,
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: 500),
    ).copyWith(message: 'No space left on device');
    unawaited(service.downloadItem(item('big-1')));
    await waitFor(() => service.activeDownloads['big-1']?.error != null);
    expect(service.storageShortage, isNull);
    expect(
      service.activeDownloads['big-1']?.error,
      'No space left on device',
    );
  });

  test("a refusal naming a full disk doesn't wait for space here", () async {
    api.error = const ServerDownloadRefused('No space left on device');
    unawaited(service.downloadItem(item('big-1')));
    await waitFor(() => service.activeDownloads['big-1']?.error != null);
    expect(service.storageShortage, isNull);
  });

  test('the queue waits for the server and keeps its order', () async {
    api.error = const SocketException('Connection refused');
    api.onRequest = () => connectivity.answers = false;
    unawaited(service.downloadItems([item('big-1'), item('big-2')]));
    await waitFor(
      () => service.waitReasonFor('big-1') == DownloadWait.server,
    );
    expect(service.waitReasonFor('big-2'), DownloadWait.server);
    expect(api.requested, ['big-1']);
    expect(service.activeDownloads.keys, containsAll(['big-1', 'big-2']));
    await waitFor(
      () async => (await saved()).every(
        (row) => row.status == QueuedDownloadStatus.waiting,
      ),
    );

    api
      ..error = null
      ..onRequest = null
      ..parked.add('big-1');
    connectivity.set(true);
    await waitFor(() => api.requested.length == 2);
    expect(api.requested, ['big-1', 'big-1']);
  });

  test('a failure while the server answers is a failure', () async {
    api.error = StateError('refused');
    unawaited(service.downloadItem(item('big-1')));
    await waitFor(() => service.activeDownloads['big-1']?.error != null);
    expect(service.waitReasonFor('big-1'), isNull);
  });

  group('WiFi only', () {
    setUp(() => prefs.set(UserPreferences.downloadWifiOnly, true));

    test('waits on mobile data and goes on with WiFi', () async {
      network.links = [ConnectivityResult.mobile];
      api.parked.add('big-1');
      unawaited(service.downloadItems([item('big-1'), item('big-2')]));
      await waitFor(
        () => service.waitReasonFor('big-1') == DownloadWait.wifi,
      );
      expect(service.waitReasonFor('big-2'), DownloadWait.wifi);
      expect(api.requested, isEmpty);

      network.links = [ConnectivityResult.wifi];
      connectivity.set(true);
      await waitFor(() => api.requested.isNotEmpty);
      expect(api.requested, ['big-1']);
    });

    test('allows Ethernet', () async {
      network.links = [ConnectivityResult.ethernet];
      expect(await service.wifiPolicyAllowsDownload(), isTrue);
    });
  });
}
