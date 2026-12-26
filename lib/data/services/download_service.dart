import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max, min;

import 'package:background_downloader/background_downloader.dart' as bgd;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState, WidgetsBinding;
import 'package:get_it/get_it.dart';
import 'package:path/path.dart' as p;
import 'package:playback_core/playback_core.dart' show MediaStreamResolver;
import 'package:server_core/server_core.dart';
import 'package:uuid/uuid.dart';

import '../../auth/repositories/server_repository.dart';
import '../../l10n/current_app_localizations.dart';
import '../../platform/device_storage.dart';
import '../../platform/ios_storage.dart';
import '../../playback/subtitle_formats.dart';
import '../../preference/user_preferences.dart';
import '../../util/disk_free_space.dart';
import '../../util/download_grouping.dart' show downloadNotificationLabel;
import '../../util/download_utils.dart';
import '../../util/mp4_duration.dart';
import '../../util/platform_detection.dart';
import '../../util/server_url.dart';
import '../database/offline_database.dart';
import '../models/aggregated_item.dart';
import '../models/download_quality.dart';
import '../models/download_source.dart';
import '../offline/connectivity_aware_media_server_client.dart';
import '../offline/offline_media_segments.dart';
import 'auto_download_downloader.dart';
import '../repositories/offline_repository.dart';
import '../utils/next_up_enrichment.dart';
import 'background_download_coordinator.dart';
import 'book_reader_service.dart';
import 'connectivity_service.dart';
import 'download_notification_service.dart';
import 'legacy_download_engine.dart';
import 'media3_transmux_downloader.dart';
import 'media_server_client_factory.dart';
import 'media_store_service.dart';
import 'storage_path_service.dart';
import 'web_download_helper.dart';

class DownloadProgress {
  final String itemId;
  final String fileName;
  final double progress;
  final int bytesReceived;
  final bool isComplete;
  final String? error;
  final DownloadQuality quality;

  /// True while the download waits in the scheduler queue for a free
  /// concurrency slot. The placeholder stays listed until the real transfer
  /// progress replaces it, so UIs can show (and cancel) the waiting item.
  final bool isQueued;

  /// Queued or transferring: neither finished nor failed.
  bool get isInFlight => !isComplete && error == null;

  /// Seconds the download is expected to still need. For transcoded
  /// downloads this is the server's own transcode estimate; for original
  /// files it is derived from the recent transfer rate. Null when unknown.
  final int? etaSeconds;

  /// Expected size of the file in bytes, or 0 when the server did not say.
  final int totalBytes;

  /// Recent transfer rate for original-quality downloads. Null for
  /// transcoded streams and until enough samples exist.
  final int? bytesPerSecond;

  const DownloadProgress({
    required this.itemId,
    required this.fileName,
    this.progress = 0,
    this.bytesReceived = 0,
    this.isComplete = false,
    this.error,
    this.quality = DownloadQuality.original,
    this.isQueued = false,
    this.etaSeconds,
    this.totalBytes = 0,
    this.bytesPerSecond,
  });

  bool get isTranscoded => quality.isTranscoded;

  /// Copy with some fields replaced. [clearRate] drops the transfer rate and
  /// remaining time, which a plain null argument cannot express.
  DownloadProgress copyWith({
    double? progress,
    int? etaSeconds,
    bool clearRate = false,
  }) => DownloadProgress(
    itemId: itemId,
    fileName: fileName,
    progress: progress ?? this.progress,
    bytesReceived: bytesReceived,
    isComplete: isComplete,
    error: error,
    quality: quality,
    isQueued: isQueued,
    etaSeconds: clearRate ? null : (etaSeconds ?? this.etaSeconds),
    totalBytes: totalBytes,
    bytesPerSecond: clearRate ? null : bytesPerSecond,
  );

  /// True while the transfer has effectively finished but the file is still
  /// being moved to its final location and validated. Progress is clamped to
  /// 0.99 during this window, so without this the UI looks stuck at 99%.
  bool get isFinalizing => !isComplete && error == null && progress >= 0.99;
}

/// Progress of the batch started from one series, season or collection page.
/// [current] is the item whose percentage to show, preferring a running one.
typedef BatchProgress = ({int done, int total, DownloadProgress? current});

/// Byte progress of a transfer. The native engine also reports its own rate
/// and remaining time; the legacy engine leaves them null and the service
/// derives them from the byte samples instead.
typedef _ProgressCallback =
    void Function(
      int received,
      int total, {
      int? bytesPerSecond,
      int? etaSeconds,
    });

/// Per-attempt state for a media download running on the native
/// background_downloader engine. Keyed by itemId in
/// [DownloadService._pluginContexts]. The plugin task carries the itemId in
/// its metaData so status and progress events can be routed back here.
class _MediaDownloadContext {
  final String itemId;
  final String displayName;
  final DownloadQuality quality;
  final String savePath;
  final _ProgressCallback onReceiveProgress;
  final Completer<Response> completer = Completer<Response>();
  String currentTaskId = '';

  /// Whether the native task ever reported anything past enqueued. While this
  /// is false the task is still sitting in the scheduler.
  bool sawStart = false;

  _MediaDownloadContext({
    required this.itemId,
    required this.displayName,
    required this.quality,
    required this.savePath,
    required this.onReceiveProgress,
  });
}

/// Whether one media download should run on the native background engine.
///
/// Android keeps transcoded downloads off it. A server transcode is a chunked
/// response with no content length, and the native engine only moves a task
/// into its foreground service once it knows that length. Without that the
/// transcode runs as ordinary background work, so backgrounding the app or
/// locking the screen ends it at the nine-minute limit or as soon as the
/// system reclaims the process. The in-process engines post Moonfin's own
/// foreground notification instead, which holds the process for the whole
/// transfer. Original quality downloads are finite responses, so Android
/// takes the native engine for them like every other platform.
///
/// Destinations on removable storage also stay on the legacy engine: the
/// native engine stages its temp file on internal storage and its completing
/// move across volumes is a full copy, a long visible wait for a
/// multi-gigabyte file.
@visibleForTesting
bool downloadUsesPluginEngine({
  required bool pluginEngineSupported,
  required bool serverNeedsLegacyTls,
  required bool isAndroid,
  required bool qualityTranscoded,
  required bool destinationOnRemovableStorage,
}) {
  if (!pluginEngineSupported) return false;
  if (serverNeedsLegacyTls) return false;
  if (isAndroid && qualityTranscoded) return false;
  if (destinationOnRemovableStorage) return false;
  return true;
}

/// Whether a download runs through the native Media3 transmux engine, which
/// rewrites the server's fragmented live transcode into a seekable MP4 as it
/// lands. Only Android has it, and only a transcoded video needs it: an
/// original-quality file arrives with its own seek index. A server the native
/// stack already refused over TLS stays on the legacy engine.
@visibleForTesting
bool downloadUsesTransmuxEngine({
  required bool isAndroid,
  required bool qualityTranscoded,
  required bool itemSupportsTranscodedDownload,
  required bool serverNeedsLegacyTls,
}) =>
    isAndroid &&
    qualityTranscoded &&
    itemSupportsTranscodedDownload &&
    !serverNeedsLegacyTls;

/// Why a queued download isn't starting yet.
enum DownloadWait {
  server,
  wifi,
  storageLimit,
  deviceStorage;

  bool get isStorage => this == storageLimit || this == deviceStorage;
}

/// What a download takes: [bytes] on the device, and [growth] of the storage
/// used once it has replaced the copy already saved, if any.
typedef StorageNeed = ({int bytes, int growth});

/// The room left under the storage limit and on the device, each null when
/// there is no limit or the free space is unknown.
class StorageRoom {
  const StorageRoom({this.limit, this.device});

  final int? limit;
  final int? device;

  /// What stops [need] from fitting, or null. A replacement smaller than the
  /// saved copy always passes the limit.
  DownloadWait? shortageFor(StorageNeed need) {
    if (limit case final limit? when need.growth >= 0 && need.growth > limit) {
      return DownloadWait.storageLimit;
    }
    if (device case final device? when need.bytes > device) {
      return DownloadWait.deviceStorage;
    }
    return null;
  }

  StorageRoom without(StorageNeed need) => StorageRoom(
    limit: limit == null ? null : limit! - max(0, need.growth),
    device: device == null ? null : device! - need.bytes,
  );
}

/// Thrown by a download that has to go back to the queue. [need] is what it
/// takes when [reason] is storage.
class _MustWaitException implements Exception {
  const _MustWaitException(this.reason, {this.need = (bytes: 0, growth: 0)});

  final DownloadWait reason;
  final StorageNeed need;
}

/// Disk-full error numbers as they appear in exception text: 28 ENOSPC,
/// 122 Linux EDQUOT, 69 macOS EDQUOT, 112 Windows ERROR_DISK_FULL.
final RegExp _diskFullErrno = RegExp(r'errno = (28|69|112|122)\b');

/// Whether a raw engine failure description means the disk is full.
@visibleForTesting
bool looksLikeFullDisk(String description) {
  final lower = description.toLowerCase();
  return lower.contains('no space left on device') ||
      lower.contains('disk quota exceeded') ||
      lower.contains('insufficient space to store') ||
      _diskFullErrno.hasMatch(description);
}

/// Maps a raw engine failure description onto an actionable message when it
/// is a full disk, and returns it unchanged otherwise.
@visibleForTesting
String friendlyDownloadFailure(String? description) {
  final raw = description ?? 'Download failed';
  if (looksLikeFullDisk(raw)) {
    return 'The download disk is full. '
        'Free up space in the download location and retry.';
  }
  return raw;
}

/// Filter for [DownloadService.sweepStagingDir]: whether one directory entry
/// is a staging leftover that is safe to delete. Fresh files may belong to a
/// running task or carry resume data the plugin retries from, so they only
/// go when nothing is downloading at all.
@visibleForTesting
bool isSweepableStagingFile(
  FileSystemEntity entity, {
  required DateTime now,
  required bool downloadsIdle,
}) {
  if (entity is! File) return false;
  if (!p.basename(entity.path).startsWith('com.bbflight.background_downloader')) {
    return false;
  }
  if (downloadsIdle) return true;
  try {
    final age = now.difference(entity.statSync().modified);
    return age > const Duration(days: 7);
  } catch (_) {
    return false;
  }
}

/// Whether a transcode holds clearly less media than the item runs for. A
/// server that stops a transcode early still ends the stream cleanly, so the
/// short file would otherwise pass as complete.
@visibleForTesting
bool transcodeEndedEarly({
  required Duration downloaded,
  required Duration runtime,
}) {
  final tolerance = Duration(
    milliseconds: max(30000, runtime.inMilliseconds * 3 ~/ 100),
  );
  return runtime - downloaded > tolerance;
}

/// The native engine rejected the server's TLS certificate, so the download
/// should be retried on the legacy engine, which honours the user's
/// self-signed certificate setting.
class _TlsRejectedException implements Exception {}

/// Whether a native task failure is the server's certificate being refused.
///
/// Matched on the description rather than the exception type. Android maps any
/// IOException to a file system exception, and SSLHandshakeException is one, so
/// a refused certificate arrives as TaskFileSystemException rather than the
/// connection exception it reads like.
bool looksLikeTlsError(bgd.TaskException? exception) {
  if (exception == null) return false;
  final description = exception.description.toLowerCase();
  return description.contains('certificate') ||
      description.contains('handshake') ||
      description.contains('ssl') ||
      description.contains('trust anchor') ||
      description.contains('cert path') ||
      description.contains('certpath');
}

/// The native task never left the queue, so the download should be retried on
/// the legacy engine. Android runs a queued task only once the network has
/// validated against the public internet, so a LAN that reaches the server but
/// not the internet (an offline server, a captive portal, a DNS blocker eating
/// the connectivity check) leaves the task waiting forever.
class _NeverStartedException implements Exception {}

enum _DownloadActivityPhase { start, progress, stop }

class _QueuedDownload {
  _QueuedDownload(
    this.item,
    this.quality,
    this.source,
    this.mediaSourceId,
    this.audioStreamIndex, {
    this.ownerId,
  });

  final AggregatedItem item;
  final DownloadQuality quality;
  final DownloadSource source;
  final String? mediaSourceId;
  final int? audioStreamIndex;
  final String? ownerId;
  final Completer<void> completer = Completer<void>();

  /// Place in the queue, kept when the download has to go back to it.
  int order = _nextOrder++;
  static int _nextOrder = 1;

  /// Whether the user was told this one is waiting for space.
  bool spaceNoticeShown = false;

  /// The media sources are left out: they are the bulk of an item, and the
  /// download fetches them again when it starts.
  QueuedDownloadsCompanion toRow({
    required String serverId,
    required String userId,
  }) => QueuedDownloadsCompanion.insert(
    itemId: item.id,
    serverId: serverId,
    userId: userId,
    metadataJson: jsonEncode(
      {...item.rawData}
        ..remove('MediaSources')
        ..remove('MediaStreams'),
    ),
    qualityPreset: quality.name,
    downloadSource: source.name,
    mediaSourceId: Value(mediaSourceId),
    audioStreamIndex: Value(audioStreamIndex),
    ownerId: Value(ownerId),
    status: QueuedDownloadStatus.waiting,
  );

  static _QueuedDownload fromRow(QueuedDownload row) => _QueuedDownload(
    AggregatedItem(
      id: row.itemId,
      serverId: row.serverId,
      rawData: jsonDecode(row.metadataJson) as Map<String, dynamic>,
    ),
    DownloadQuality.fromName(row.qualityPreset),
    DownloadSource.fromName(row.downloadSource),
    row.mediaSourceId,
    row.audioStreamIndex,
    ownerId: row.ownerId,
  )..spaceNoticeShown =
      row.status == QueuedDownloadStatus.waiting && row.errorMessage != null;
}

class DownloadService extends ChangeNotifier implements AutoDownloadDownloader {
  final MediaServerClient _client;
  final DownloadNotificationService _notificationService;

  /// The account whose saved queue this instance owns.
  final String _userId;
  late final Dio _downloadDio;
  final LegacyDownloadEngine _legacyEngine = LegacyDownloadEngine();

  /// Contexts of media downloads running on the native plugin engine,
  /// keyed by itemId.
  final Map<String, _MediaDownloadContext> _pluginContexts = {};

  final Map<String, DownloadProgress> _activeDownloads = {};
  Map<String, DownloadProgress> get activeDownloads =>
      Map.unmodifiable(_activeDownloads);

  final Map<String, CancelToken> _cancelTokens = {};

  /// Who asked for each active download, for UI that treats automatic
  /// transfers differently. Kept for the entry's lifetime in the panel.
  final Map<String, DownloadSource> _sources = {};

  /// Who queued [itemId]: manual unless a subscription did.
  DownloadSource sourceOf(String itemId) =>
      _sources[itemId] ?? DownloadSource.manual;
  final Map<String, DateTime> _downloadStartTimes = {};
  final Map<String, double> _lastPersistedProgress = {};
  final Map<String, double> _lastNotifiedProgress = {};

  /// Progress and time of the last published update per item, for the
  /// per-item throttle in [_transferProgress].
  final Map<String, ({double progress, DateTime at})> _lastPublished = {};

  // The server side view of a running transcoded download, polled from the
  // plugin. Progress replaces the indeterminate bar and the ETA feeds the
  // label, and both simply stay empty when no plugin answers.
  final Map<String, Timer> _transcodeStatusTimers = {};
  final Map<String, double> _serverTranscodeProgress = {};
  final Map<String, int> _transcodeEtaSeconds = {};
  final Map<String, TransferRateTracker> _transferRates = {};
  final Set<String> _subtitleRepairsTried = {};

  Timer? _rateRefreshTimer;
  static const _rateStaleAfter = Duration(seconds: 5);

  Timer? _notifyTimer;
  DateTime? _lastNotifiedAt;
  bool _disposed = false;
  static const _notifyInterval = Duration(milliseconds: 80);

  /// Coalesces listener notifications into at most one per
  /// [_notifyInterval]. Queueing a whole series fires one update per episode
  /// in a single synchronous loop and every running transfer ticks several
  /// times a second; rebuilding the downloads panel for each of those made
  /// the app unusable with a few hundred queued items.
  @override
  void notifyListeners() {
    if (_disposed || _notifyTimer != null) return;
    final lastAt = _lastNotifiedAt;
    final sinceLast = lastAt == null
        ? _notifyInterval
        : DateTime.now().difference(lastAt);
    final delay = sinceLast >= _notifyInterval
        ? Duration.zero
        : _notifyInterval - sinceLast;
    _notifyTimer = Timer(delay, () {
      _notifyTimer = null;
      _lastNotifiedAt = DateTime.now();
      if (!_disposed) super.notifyListeners();
    });
  }

  bool _cancelAllRequested = false;

  final List<_QueuedDownload> _pendingDownloads = [];
  final Map<String, _QueuedDownload> _pendingDownloadByItemId = {};
  var _runningDownloadCount = 0;
  var _isDrainingDownloadQueue = false;

  /// Items past the queue that have no downloads row yet.
  final Set<String> _preparing = {};

  /// Running downloads by item, each done once it has cleaned up after itself.
  final Map<String, Future<void>> _transfers = {};

  /// Holds the queue until the server can be reached on an allowed network.
  /// The reason is null until a restored queue's first check answers.
  bool _queueHeld = false;
  DownloadWait? _holdReason;
  ConnectivityService? _heldOn;

  /// Queued items that don't fit, with the room each needs. The rest of the
  /// queue goes on without them.
  final Map<String, _MustWaitException> _waitingForSpace = {};
  StreamSubscription<int>? _storageUsedSub;
  AppLifecycleListener? _resumeListener;

  /// Set once another instance takes over, which then owns the saved queue.
  bool _replaced = false;

  /// The latest write to the saved queue. Each one waits for the last, so a
  /// removal can't overtake the save it undoes.
  Future<void> _queueWrites = Future.value();
  final List<_QueuedDownload> _unsaved = [];

  /// Saved queue entries with a transfer in this process, whichever instance
  /// started it, so a new instance doesn't start one again.
  static final Set<(String, String, String)> _transferring = {};

  (String, String, String) _queueKey(String itemId) =>
      (_serverId, _userId, itemId);

  /// What the downloads that passed the storage check take, by item, until
  /// they finish. See [_reserveStorage].
  final Map<String, StorageNeed> _reservedStorage = {};

  int _totalQueued = 0;
  int _completedCount = 0;

  /// Series of the items finished in the current batch (null for a movie),
  /// so the completion notice can name the show when there is only one.
  final Set<String?> _completedSeries = {};

  void _resetBatch() {
    _totalQueued = 0;
    _completedCount = 0;
    _completedSeries.clear();
  }

  /// "Series S1:E1" or the item's name, for the system notifications.
  static String _notificationLabel(AggregatedItem item) =>
      downloadNotificationLabel(
        currentAppLocalizations(),
        name: item.name,
        seriesName: item.seriesName,
        season: item.parentIndexNumber,
        episode: item.indexNumber,
      );

  Future<void> _notifyDownloadError(String label, String error) =>
      _notificationService.showError(
        itemName: label,
        error: error,
        transfersRemain: _activeDownloads.values.any(
          (download) => !download.isComplete && download.error == null,
        ),
      );

  /// Batches still awaiting completion. Counters reset only when the last
  /// one finishes, so an automatic batch can run beside a manual one.
  int _openBatches = 0;

  /// Bumped by [cancelAll] so a cancelled batch that finishes late cannot
  /// reset the counters of a batch queued after it.
  int _batchGeneration = 0;
  int get totalQueued => _totalQueued;
  int get completedCount => _completedCount;
  bool get isBatchDownloading =>
      _totalQueued > 0 && _completedCount < _totalQueued;

  /// Items of the batches started from a series, season or collection page,
  /// keyed by that page's item id, so each page reports only its own batch
  /// rather than the global counters.
  final Map<String, Set<String>> _batchItemsByOwner = {};

  /// Progress of the batch started from [ownerId], or null when none of its
  /// items is still queued or transferring.
  BatchProgress? batchProgressFor(String ownerId) {
    final ids = _batchItemsByOwner[ownerId];
    if (ids == null) return null;
    DownloadProgress? current;
    var remaining = 0;
    for (final id in ids) {
      final progress = _activeDownloads[id];
      if (progress == null || !progress.isInFlight) continue;
      remaining++;
      if (current == null || (current.isQueued && !progress.isQueued)) {
        current = progress;
      }
    }
    if (remaining == 0) return null;
    return (done: ids.length - remaining, total: ids.length, current: current);
  }

  /// Shared by every instance, so a listener keeps hearing about failures
  /// after an account switch replaces the service.
  static final StreamController<String> _errorController =
      StreamController<String>.broadcast();
  static Stream<String> get errors => _errorController.stream;

  void _emitError(String message) => _errorController.add(message);

  DownloadService(
    this._client,
    this._notificationService, {
    this._userId = '',
  }) {
    _downloadDio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 30),
        receiveTimeout: const Duration(hours: 6),
      ),
    );
    // Artwork and subtitles arrive as a run of separate files with gaps in
    // between, and no screen is waiting on them, so the pool holds on to a
    // connection long enough to save a handshake apiece.
    configureServerDio(_downloadDio, idleTimeout: const Duration(seconds: 120));
    _coordinator?.attach(
      statusHandler: _onTaskStatus,
      progressHandler: _onTaskProgress,
    );
    _prefs.addListener(_onPreferencesChanged);
    _configureNativeDownloadConcurrency();
  }

  bool isDownloading(String itemId) => _activeDownloads.containsKey(itemId);

  /// Items queued or transferring right now: neither finished nor failed.
  @override
  Set<String> get inFlightItemIds => {
    for (final entry in _activeDownloads.entries)
      if (entry.value.isInFlight) entry.key,
  };

  /// The app-lifetime coordinator for the native download engine, or null
  /// when it isn't registered (unsupported platform, tests).
  BackgroundDownloadCoordinator? get _coordinator =>
      GetIt.instance.isRegistered<BackgroundDownloadCoordinator>()
      ? GetIt.instance<BackgroundDownloadCoordinator>()
      : null;

  bool get _pluginEngineSupported =>
      BackgroundDownloadCoordinator.isSupported &&
      _coordinator != null &&
      (PlatformDetection.isIOS ||
          PlatformDetection.isAndroid ||
          PlatformDetection.isDesktop);

  /// Whether the native engine handles this media download, or the legacy
  /// in-process engine does. A server whose certificate the native engine
  /// refused (see [_serverNeedsLegacyTls]) always downloads through the
  /// legacy engine, on every platform.
  bool _pluginEngineFor(
    DownloadQuality quality, {
    required bool destinationOnRemovableStorage,
  }) => downloadUsesPluginEngine(
    pluginEngineSupported: _pluginEngineSupported,
    serverNeedsLegacyTls: _serverNeedsLegacyTls,
    isAndroid: PlatformDetection.isAndroid,
    qualityTranscoded: quality.isTranscoded,
    destinationOnRemovableStorage: destinationOnRemovableStorage,
  );

  /// On iOS and Android the plugin posts its own download notifications for
  /// the downloads it runs. The desktop plugin engine and the legacy engine
  /// post none, so those keep the flutter_local_notifications path.
  bool _pluginNotificationsFor(
    DownloadQuality quality, {
    required bool destinationOnRemovableStorage,
  }) =>
      _pluginEngineFor(
        quality,
        destinationOnRemovableStorage: destinationOnRemovableStorage,
      ) &&
      (PlatformDetection.isIOS || PlatformDetection.isAndroid);

  // Memoized because this is checked from every progress callback.
  String? _legacyTlsRawCache;
  bool _legacyTlsResult = false;

  late final String _serverHost = Uri.tryParse(_client.baseUrl)?.host ?? '';

  ClientCertificateMaterial? get _clientCertificate =>
      clientCertificateFor(_serverHost);

  bool get _serverNeedsLegacyTls {
    // A background URLSession can't answer a client certificate challenge.
    if (PlatformDetection.isIOS && _clientCertificate != null) return true;
    final raw = _prefs.get(UserPreferences.legacyDownloadEngineServers);
    if (raw != _legacyTlsRawCache) {
      _legacyTlsRawCache = raw;
      try {
        _legacyTlsResult =
            raw.isNotEmpty &&
            (jsonDecode(raw) as List).contains(_client.baseUrl);
      } catch (_) {
        _legacyTlsResult = false;
      }
    }
    return _legacyTlsResult;
  }

  Future<void> _markServerNeedsLegacyTls() async {
    final raw = _prefs.get(UserPreferences.legacyDownloadEngineServers);
    List<dynamic> servers;
    try {
      servers = raw.isEmpty ? <dynamic>[] : jsonDecode(raw) as List;
    } catch (_) {
      servers = <dynamic>[];
    }
    if (!servers.contains(_client.baseUrl)) {
      servers.add(_client.baseUrl);
      await _prefs.set(
        UserPreferences.legacyDownloadEngineServers,
        jsonEncode(servers),
      );
    }
  }

  UserPreferences get _prefs => GetIt.instance<UserPreferences>();

  int get _maximumConcurrentDownloads =>
      _prefs.effectiveDownloadConcurrentCount;

  void _onPreferencesChanged() {
    if (_queueHeld) unawaited(_releaseQueueIfReachable());
    unawaited(_startWhatFits());
    _drainDownloadQueue();
    _configureNativeDownloadConcurrency();
  }

  void _configureNativeDownloadConcurrency() {
    final coordinator = _coordinator;
    if (coordinator == null) return;
    unawaited(coordinator.configureMaximumConcurrentDownloads());
  }

  /// Downloads queued together, like a whole season, share one write.
  void _saveToQueue(_QueuedDownload download) {
    _unsaved.add(download);
    if (_unsaved.length > 1) return;
    _writeQueue(() {
      final rows = [
        for (final download in _unsaved)
          download.toRow(serverId: _serverId, userId: _userId),
      ];
      _unsaved.clear();
      return _offlineRepo.saveQueuedDownloads(rows);
    });
  }

  void _removeFromSavedQueue(String itemId) => _writeQueue(
    () => _offlineRepo.deleteQueuedDownload(
      serverId: _serverId,
      userId: _userId,
      itemId: itemId,
    ),
  );

  void _updateSavedQueue(
    String itemId,
    QueuedDownloadStatus status, {
    String? error,
    String? metadataJson,
  }) => _writeQueue(
    () => _offlineRepo.updateQueuedDownload(
      serverId: _serverId,
      userId: _userId,
      itemId: itemId,
      status: status,
      error: error,
      metadataJson: metadataJson,
    ),
  );

  /// Drops a finished or cancelled download from the saved queue, and keeps a
  /// failed one there to retry.
  void _settleSavedQueue(String itemId) {
    final download = _activeDownloads[itemId];
    final error = download?.error;
    if (error != null) {
      ServerLog.downloads(
        '$itemId failed',
        level: ServerLogLevel.warning,
        error: error,
      );
    } else {
      ServerLog.downloads(
        '$itemId ${download?.isComplete ?? false ? 'finished' : 'cancelled'}',
      );
    }
    error == null
        ? _removeFromSavedQueue(itemId)
        : _updateSavedQueue(itemId, QueuedDownloadStatus.failed, error: error);
  }

  void _writeQueue(Future<void> Function() write) {
    _queueWrites = _queueWrites.then((_) => write()).catchError((Object e) {
      ServerLog.downloads(
        'Queue not saved',
        level: ServerLogLevel.warning,
        error: e,
      );
    });
  }

  /// Lists the downloads that were unfinished when the app last closed. The
  /// waiting ones, and originals that were cut off, start once the server can
  /// be reached. Failed ones wait for a retry.
  Future<void> _restoreQueue() async {
    final waiting = <QueuedDownload>[];
    try {
      await _queueWrites;
      final rows = await _offlineRepo.getQueuedDownloads(
        serverId: _serverId,
        userId: _userId,
      );
      for (final row in rows) {
        if (inFlightItemIds.contains(row.itemId)) continue;
        if (row.status == QueuedDownloadStatus.waiting) {
          waiting.add(row);
          continue;
        }
        if (_transferring.contains(_queueKey(row.itemId))) continue;
        var error = row.errorMessage;
        if (row.status == QueuedDownloadStatus.started) {
          final saved = await _offlineRepo.getItem(row.itemId);
          // A finished copy here is the one a second download was to replace.
          final replacing = saved?.downloadStatus == 2;
          if (replacing
              ? !DownloadQuality.fromName(row.qualityPreset).isTranscoded
              : saved?.downloadStatus != 3) {
            waiting.add(row);
            continue;
          }
          error = replacing ? _interruptedTranscode : saved?.errorMessage;
          _updateSavedQueue(
            row.itemId,
            QueuedDownloadStatus.failed,
            error: error,
          );
        }
        _listFailed(row, error ?? '');
      }
      for (final row in rows) {
        if (row.ownerId case final ownerId?
            when row.status != QueuedDownloadStatus.failed) {
          _batchItemsByOwner.putIfAbsent(ownerId, () => {}).add(row.itemId);
        }
      }
    } catch (e) {
      ServerLog.downloads(
        'Queue not restored',
        level: ServerLogLevel.warning,
        error: e,
      );
    }
    if (_replaced || waiting.isEmpty) return;
    ServerLog.downloads('Restored ${waiting.length} waiting downloads');
    _queueHeld = true;
    for (final row in waiting) {
      _enqueue(_QueuedDownload.fromRow(row));
    }
    unawaited(_startRestoredQueue());
  }

  void _listFailed(QueuedDownload row, String error) {
    final download = _QueuedDownload.fromRow(row);
    _sources[row.itemId] = download.source;
    _activeDownloads[row.itemId] = DownloadProgress(
      itemId: row.itemId,
      fileName: download.item.name,
      error: error,
      quality: download.quality,
    );
    notifyListeners();
  }

  /// Queues a failed download again, as it was first asked for. False when it
  /// is no longer in the saved queue.
  Future<bool> retryDownload(String itemId) async {
    await _queueWrites;
    final row = await _offlineRepo.getQueuedDownload(
      serverId: _serverId,
      userId: _userId,
      itemId: itemId,
    );
    if (row == null) return false;
    final download = _QueuedDownload.fromRow(row);
    unawaited(
      downloadItem(
        download.item,
        quality: download.quality,
        source: download.source,
        mediaSourceId: download.mediaSourceId,
        audioStreamIndex: download.audioStreamIndex,
        ownerId: download.ownerId,
      ).catchError((_) {}),
    );
    return true;
  }

  /// Takes a failed download off the list for good.
  Future<void> dismissFailedDownload(String itemId) async {
    if (_activeDownloads[itemId]?.error == null) return;
    _activeDownloads.remove(itemId);
    _removeFromSavedQueue(itemId);
    notifyListeners();
    final row = await _offlineRepo.getItem(itemId);
    if (row?.downloadStatus == 3) await _offlineRepo.deleteItem(itemId);
  }

  Future<void> _startRestoredQueue() async {
    _holdQueue(null);
    try {
      await _connectivity?.recheckNow();
    } catch (_) {}
    await _releaseQueueIfReachable();
  }

  ConnectivityService? get _connectivity =>
      GetIt.instance.isRegistered<ConnectivityService>()
      ? GetIt.instance<ConnectivityService>()
      : null;

  void _holdQueue(DownloadWait? reason) {
    if (_replaced) return;
    if (reason != null && reason != _holdReason) {
      ServerLog.downloads('Queue waiting (${reason.name})');
    }
    _queueHeld = true;
    _holdReason = reason;
    _heldOn ??= _connectivity?..addListener(_releaseQueueIfReachable);
    notifyListeners();
  }

  Future<void> _releaseQueueIfReachable() async {
    if (!_queueHeld) return;
    if (!(_heldOn?.canReachServer ?? true)) {
      _holdQueue(DownloadWait.server);
      return;
    }
    final allowed = await _checkWifiPolicy();
    if (!_queueHeld) return;
    if (!allowed) {
      _holdQueue(DownloadWait.wifi);
      return;
    }
    _stopHoldingQueue();
    ServerLog.downloads('Queue continuing');
    notifyListeners();
    _drainDownloadQueue();
  }

  void _stopHoldingQueue() {
    _queueHeld = false;
    _holdReason = null;
    _heldOn?.removeListener(_releaseQueueIfReachable);
    _heldOn = null;
  }

  /// Why [itemId] is waiting, or null when it isn't queued or is only waiting
  /// its turn.
  DownloadWait? waitReasonFor(String itemId) {
    if (!_pendingDownloadByItemId.containsKey(itemId)) return null;
    return _waitingForSpace[itemId]?.reason ??
        (_queueHeld ? _holdReason : null);
  }

  /// How many downloads don't fit, and what they ran into. Null when none.
  ({int count, DownloadWait reason})? get storageShortage {
    if (_waitingForSpace.isEmpty) return null;
    final deviceFull = _waitingForSpace.values.any(
      (wait) => wait.reason == DownloadWait.deviceStorage,
    );
    return (
      count: _waitingForSpace.length,
      reason: deviceFull
          ? DownloadWait.deviceStorage
          : DownloadWait.storageLimit,
    );
  }

  /// Returns a download that can't run now to its place in the queue.
  void _putBack(_QueuedDownload queued, _MustWaitException wait) {
    final itemId = queued.item.id;
    ServerLog.downloads('$itemId back in the queue (${wait.reason.name})');
    _updateSavedQueue(
      itemId,
      QueuedDownloadStatus.waiting,
      error: queued.spaceNoticeShown ? wait.reason.name : null,
    );
    if (_replaced) {
      _activeDownloads.remove(itemId);
      if (!queued.completer.isCompleted) queued.completer.complete();
      return;
    }
    if (wait.reason.isStorage) {
      _waitingForSpace[itemId] = wait;
      _watchForSpace();
    } else {
      _holdQueue(wait.reason);
    }
    _enqueue(queued);
    if (_activeDownloads.values.every((d) => !d.isInFlight || d.isQueued)) {
      unawaited(_notificationService.dismiss());
    }
  }

  /// Looks for room again whenever saved files change or the app comes back
  /// to the front, for as long as something is waiting for it.
  void _watchForSpace() {
    if (_waitingForSpace.isEmpty) {
      unawaited(_storageUsedSub?.cancel());
      _storageUsedSub = null;
      _resumeListener?.dispose();
      _resumeListener = null;
      return;
    }
    _storageUsedSub ??= _offlineRepo
        .watchTotalStorageUsed()
        .distinct()
        .skip(1)
        .listen((_) => unawaited(_startWhatFits()));
    _resumeListener ??= AppLifecycleListener(
      onResume: () => unawaited(_startWhatFits()),
    );
  }

  /// Starts the downloads waiting for space that fit now, in queue order.
  Future<void> _startWhatFits() async {
    if (_waitingForSpace.isEmpty) return;
    var room = await storageRoom();
    var released = false;
    for (final queued in _pendingDownloads) {
      final wait = _waitingForSpace[queued.item.id];
      if (wait == null) continue;
      if (room.shortageFor(wait.need) != null) continue;
      room = room.without(wait.need);
      _waitingForSpace.remove(queued.item.id);
      queued.spaceNoticeShown = false;
      released = true;
    }
    if (!released) return;
    _watchForSpace();
    notifyListeners();
    _drainDownloadQueue();
  }

  /// Says once that downloads are waiting for space, after the rest of the
  /// queue has been tried so the count is right. A message in the app while it
  /// is open, and a notification otherwise.
  void _showSpaceNotice() {
    final shortage = storageShortage;
    if (shortage == null || _preparing.isNotEmpty) return;
    if (_pendingDownloads.length > _waitingForSpace.length) return;
    final untold = _pendingDownloads.where((d) => !d.spaceNoticeShown).toList();
    if (untold.isEmpty) return;
    for (final queued in untold) {
      queued.spaceNoticeShown = true;
      _updateSavedQueue(
        queued.item.id,
        QueuedDownloadStatus.waiting,
        error: _waitingForSpace[queued.item.id]!.reason.name,
      );
    }
    final l10n = currentAppLocalizations();
    final title = shortage.reason == DownloadWait.storageLimit
        ? l10n.downloadStorageLimitTitle
        : l10n.autoDownloadStorageFull;
    final body = l10n.downloadsWaitingForSpace(shortage.count);
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _emitError('$title. $body');
    } else {
      unawaited(_notificationService.showWaitingForSpace(title, body));
    }
  }

  /// Whether a failed download should go back to the queue: the disk filled
  /// up, or the server or the allowed network went away. Null when the
  /// failure is the download's own.
  Future<DownloadWait?> _waitAfterFailure(Object error) async {
    if (_isFullDisk(error)) return DownloadWait.deviceStorage;
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (status != null && status < 500) return null;
    }
    if (await _serverIsGone()) return DownloadWait.server;
    return await _checkWifiPolicy() ? null : DownloadWait.wifi;
  }

  /// The text of a refusal or an HTTP error is the server's, and so is any
  /// full disk in it.
  bool _isFullDisk(Object error) {
    if (error is ServerDownloadRefused) return false;
    if (error is! DioException) return looksLikeFullDisk('$error');
    if ((error.response?.statusCode ?? 0) >= 400) return false;
    return looksLikeFullDisk('${error.message} ${error.error}');
  }

  Future<bool> _serverIsGone() async {
    final connectivity = _connectivity;
    if (connectivity == null) return false;
    try {
      await connectivity.recheckNow();
    } catch (_) {}
    return !connectivity.canReachServer;
  }

  /// Clears what a cut-off transfer left, before it goes back to the queue.
  /// A finished copy of the item is left alone.
  Future<void> _discardUnfinished(String itemId, String? savePath) async {
    if (savePath != null) {
      try {
        await _deleteFileArtifacts(savePath);
      } catch (_) {}
    }
    await _offlineRepo.deleteUnfinishedItem(itemId);
  }

  /// The wait for a transfer that filled the disk. It was let in on an
  /// estimate, so it needs clearly more room than there is now.
  Future<_MustWaitException> _waitForMoreSpace(
    String itemId,
    StorageNeed need,
  ) async {
    _reservedStorage.remove(itemId);
    final room = (await storageRoom()).device ?? 0;
    return _MustWaitException(
      DownloadWait.deviceStorage,
      need: (
        bytes: max(need.bytes, room + _freeSpaceMargin),
        growth: need.growth,
      ),
    );
  }

  void _drainDownloadQueue() {
    if (_isDrainingDownloadQueue || _cancelAllRequested || _queueHeld) return;
    _isDrainingDownloadQueue = true;
    try {
      while (_runningDownloadCount < _maximumConcurrentDownloads) {
        final next = _pendingDownloads.indexWhere(
          (queued) => !_waitingForSpace.containsKey(queued.item.id),
        );
        if (next < 0) break;
        if (!(_connectivity?.canReachServer ?? true)) {
          _holdQueue(DownloadWait.server);
          break;
        }
        final queued = _pendingDownloads.removeAt(next);
        _pendingDownloadByItemId.remove(queued.item.id);
        _runningDownloadCount++;
        _trackTransfer(queued.item.id, _runQueuedDownload(queued));
      }
    } finally {
      _isDrainingDownloadQueue = false;
    }
  }

  void _trackTransfer(String itemId, Future<void> transfer) {
    late final Future<void> tracked;
    tracked = transfer.whenComplete(() {
      if (identical(_transfers[itemId], tracked)) _transfers.remove(itemId);
    });
    _transfers[itemId] = tracked;
    tracked.ignore();
  }

  Future<void> _runQueuedDownload(_QueuedDownload queued) async {
    // Registered as soon as the item leaves the scheduler queue, not when
    // the transfer starts, so cancelDownload works throughout the
    // preparation window (metadata fetch, limit checks, path setup). A
    // cancelled leftover token from a previous attempt is replaced.
    final cancelToken = _cancelTokens[queued.item.id] = CancelToken();
    _MustWaitException? putBack;
    _preparing.add(queued.item.id);
    ServerLog.downloads('${queued.item.id} starting');
    try {
      await _downloadItemNow(
        queued.item,
        quality: queued.quality,
        source: queued.source,
        mediaSourceId: queued.mediaSourceId,
        audioStreamIndex: queued.audioStreamIndex,
      );
      if (!queued.completer.isCompleted) queued.completer.complete();
    } on _MustWaitException catch (wait) {
      _cancelTokens.remove(queued.item.id);
      if (cancelToken.isCancelled) {
        _activeDownloads.remove(queued.item.id);
        if (!queued.completer.isCompleted) queued.completer.complete();
      } else {
        putBack = wait;
      }
    } catch (error, stackTrace) {
      // If the attempt escaped before creating its real progress entry, the
      // queued placeholder would be orphaned: uncancellable and unretryable.
      // Replace it with an error entry so the item stays actionable.
      final progress = _activeDownloads[queued.item.id];
      final repairedPlaceholder = progress != null && progress.isQueued;
      if (repairedPlaceholder) {
        _activeDownloads[queued.item.id] = DownloadProgress(
          itemId: queued.item.id,
          fileName: progress.fileName,
          error: error.toString(),
          quality: queued.quality,
        );
        _emitError('${queued.item.name}: ${error.toString()}');
        notifyListeners();
      }
      if (!queued.completer.isCompleted) {
        if (repairedPlaceholder) {
          // The failure is already visible as an error entry, so
          // fire-and-forget callers get no unhandled async error.
          queued.completer.complete();
        } else {
          queued.completer.completeError(error, stackTrace);
        }
      }
    } finally {
      final neverStarted = _preparing.remove(queued.item.id);
      _transferring.remove(_queueKey(queued.item.id));
      _reservedStorage.remove(queued.item.id);
      _runningDownloadCount--;
      if (putBack != null) {
        _putBack(queued, putBack);
      } else {
        if (!neverStarted || !_replaced) _settleSavedQueue(queued.item.id);
        unawaited(_startWhatFits());
      }
      _drainDownloadQueue();
      _showSpaceNotice();
    }
  }

  bool _canClearCancelAllGate() {
    // Queued placeholders are not transfers; cancelAll removes the ones still
    // waiting and the rest are overwritten when their transfer starts.
    return _cancelTokens.isEmpty &&
        _activeDownloads.values.every(
          (d) => d.isComplete || d.error != null || d.isQueued,
        );
  }

  bool _shouldPersistProgress(String itemId, double progress) {
    final last = _lastPersistedProgress[itemId];
    if (last == null || progress >= 0.99 || (progress - last) >= 0.05) {
      _lastPersistedProgress[itemId] = progress;
      return true;
    }
    return false;
  }

  bool _shouldUpdateSystemNotification(String itemId, double progress) {
    final last = _lastNotifiedProgress[itemId];
    if (last == null || progress >= 0.99 || (progress - last) >= 0.02) {
      _lastNotifiedProgress[itemId] = progress;
      return true;
    }
    return false;
  }

  /// Whether the Wi-Fi-only preference allows a download to start now.
  @override
  Future<bool> wifiPolicyAllowsDownload() => _checkWifiPolicy();

  @override
  Future<bool> canTransferInBackground(DownloadQuality quality) async {
    // Chunked transcodes cannot be promoted to the plugin's foreground
    // service on Android nor held by an iOS background slot.
    if (quality.isTranscoded) return false;
    final root = await _storagePath.getOfflineRoot();
    return _pluginEngineFor(
      quality,
      destinationOnRemovableStorage: await _storagePath.isOnRemovableStorage(
        root.path,
      ),
    );
  }

  @override
  Future<void> waitForNativeHandoff({required Duration timeout}) async {
    final deadline = DateTime.now().add(timeout);
    while (_preparingDownloads && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  /// A download that has no native task yet: still waiting for a
  /// concurrency slot, or past that but in its metadata fetch, path setup,
  /// or the enqueue call itself. A freshly queued item is a placeholder
  /// until the slot drains, so leaving those out would end the wait before
  /// the transfer even started.
  bool get _preparingDownloads => _activeDownloads.entries.any(
    (entry) =>
        !entry.value.isComplete &&
        entry.value.error == null &&
        !(_queueHeld && _pendingDownloadByItemId.containsKey(entry.key)) &&
        !_waitingForSpace.containsKey(entry.key) &&
        (_pluginContexts[entry.key]?.currentTaskId.isEmpty ?? true),
  );

  /// Kept free on the device, so a download never fills the volume. No less
  /// than [BackgroundDownloadCoordinator.freeSpaceMarginMb], or the plugin
  /// would stop a transfer that was let in here.
  static const _freeSpaceMargin =
      BackgroundDownloadCoordinator.freeSpaceMarginMb * 1024 * 1024;

  /// Reserved bytes that aren't on the disk yet.
  int get _unwrittenReservedBytes => _reservedStorage.entries.fold<int>(
    0,
    (sum, entry) =>
        sum +
        max(
          0,
          entry.value.bytes - (_activeDownloads[entry.key]?.bytesReceived ?? 0),
        ),
  );

  Future<int?> _deviceFreeBytes() async {
    try {
      final root = await _storagePath.getOfflineRoot();
      final free =
          await DeviceStorage.instance.freeBytes(root.path) ??
          await availableDiskSpaceBytes(root.path);
      debugPrint('[DownloadService] free space at ${root.path}: $free');
      return free;
    } catch (e) {
      debugPrint('[DownloadService] free space unknown: $e');
      return null;
    }
  }

  /// Room for new downloads. What was let in but isn't saved yet counts as
  /// used, or downloads starting together could overshoot.
  Future<StorageRoom> storageRoom() async {
    int? limit;
    final limitMb = _prefs.get(UserPreferences.downloadStorageLimitMb);
    if (limitMb > 0) {
      final used = await _offlineRepo.getTotalStorageUsed();
      final reserved = _reservedStorage.values.fold<int>(
        0,
        (sum, need) => sum + max(0, need.growth),
      );
      limit = limitMb * 1024 * 1024 - used - reserved;
    }
    final free = await _deviceFreeBytes();
    final device = free == null
        ? null
        : free - _freeSpaceMargin - _unwrittenReservedBytes;
    debugPrint('[DownloadService] room: limit=$limit device=$device');
    return StorageRoom(limit: limit, device: device);
  }

  @override
  Future<int?> storageHeadroomBytes() async {
    final StorageRoom(:limit, :device) = await storageRoom();
    final room = limit == null || device == null
        ? limit ?? device
        : min(limit, device);
    return room?.clamp(0, 1 << 62);
  }

  /// The sizes of the copies already saved, by item id.
  Future<Map<String, int>> savedCopyBytes(List<AggregatedItem> items) async => {
    for (final item in items)
      if (await _finishedCopy(item) case final copy?)
        item.id: copy.fileSizeBytes,
  };

  /// Sets [need] aside for a download, or says what stops it. Downloads
  /// starting together are checked one at a time, each counting the last.
  Future<DownloadWait?> _reserveStorage(String itemId, StorageNeed need) {
    final check = _storageCheck.then((_) async {
      final shortage = (await storageRoom()).shortageFor(need);
      if (shortage == null) _reservedStorage[itemId] = need;
      return shortage;
    });
    _storageCheck = check.then((_) {}, onError: (_) {});
    return check;
  }

  Future<void> _storageCheck = Future.value();

  Future<bool> _checkWifiPolicy() async {
    if (!_prefs.get(UserPreferences.downloadWifiOnly)) return true;
    if (PlatformDetection.isAppleTV) return true;
    final results = await Connectivity().checkConnectivity();
    return results.any(
      (r) => r == ConnectivityResult.wifi || r == ConnectivityResult.ethernet,
    );
  }

  StoragePathService get _storagePath => GetIt.instance<StoragePathService>();
  OfflineRepository get _offlineRepo => GetIt.instance<OfflineRepository>();

  String _fileNameBaseFromPath(String savePath) {
    return p.basenameWithoutExtension(savePath);
  }

  Future<void> _deleteSubtitleFiles(Directory dir, String fileNameBase) async {
    if (!await dir.exists()) {
      return;
    }

    final prefix = '${fileNameBase}_sub_';
    await for (final entity in dir.list()) {
      if (entity is! File) {
        continue;
      }

      final name = p.basename(entity.path);
      if (name.startsWith(prefix)) {
        await entity.delete();
      }
    }
  }

  Future<void> _deleteEmptyDirectoriesUpTo(
    Directory start,
    Directory root,
  ) async {
    var current = start;

    while (p.isWithin(root.path, current.path) &&
        !p.equals(current.path, root.path)) {
      if (!await current.exists()) {
        current = current.parent;
        continue;
      }

      if (!await current.list().isEmpty) {
        break;
      }

      final parent = current.parent;
      await current.delete();
      current = parent;
    }
  }

  Future<void> _deleteFileArtifacts(String savePath) async {
    final offlineRoot = await _storagePath.getOfflineRoot();
    await _deleteFileArtifactsWithinRoot(savePath, offlineRoot);
  }

  Future<void> _deleteFileArtifactsWithinRoot(
    String savePath,
    Directory offlineRoot,
  ) async {
    final file = File(savePath);
    if (await file.exists()) {
      await file.delete();
    }

    final parent = file.parent;
    await _deleteSubtitleFiles(parent, _fileNameBaseFromPath(savePath));
    await _deleteEmptyDirectoriesUpTo(parent, offlineRoot);
  }

  Future<void> _deleteCandidateFileArtifacts(
    Directory dir,
    AggregatedItem item,
    Directory offlineRoot,
  ) async {
    final candidatePaths = _candidateSavePaths(
      dir,
      item,
    ).toList(growable: false);
    final fileNameBases = candidatePaths.map(_fileNameBaseFromPath).toSet();

    for (final savePath in candidatePaths) {
      final file = File(savePath);
      if (await file.exists()) {
        await file.delete();
      }
    }

    for (final fileNameBase in fileNameBases) {
      await _deleteSubtitleFiles(dir, fileNameBase);
    }

    await _deleteEmptyDirectoriesUpTo(dir, offlineRoot);
  }

  Future<void> _deleteImagesForIds(
    Iterable<String> itemIds,
    Directory imageDir,
  ) async {
    for (final itemId in itemIds.toSet()) {
      await _deleteItemImages(itemId, imageDir);
    }
  }

  Future<void> _cleanupEpisodeContainers(
    AggregatedItem episode,
    Directory imageDir,
  ) async {
    if (episode.seasonId != null) {
      final seasonEpisodes = await _offlineRepo.getSeasonEpisodes(
        episode.seasonId!,
      );
      if (seasonEpisodes.isEmpty) {
        await _offlineRepo.deleteItem(episode.seasonId!);
        await _deleteItemImages(episode.seasonId!, imageDir);
      }
    }

    if (episode.seriesId != null) {
      final seriesEpisodes = await _offlineRepo.getSeriesEpisodes(
        episode.seriesId!,
      );
      if (seriesEpisodes.isEmpty) {
        await _offlineRepo.deleteItem(episode.seriesId!);
        await _deleteItemImages(episode.seriesId!, imageDir);
      }
    }
  }

  Iterable<String> _candidateSavePaths(
    Directory dir,
    AggregatedItem item,
  ) sync* {
    final seenPaths = <String>{};

    for (final quality in DownloadQuality.values) {
      final savePath = '${dir.path}/${_buildFileName(item, quality)}';
      if (seenPaths.add(savePath)) {
        yield savePath;
      }
    }
  }

  double _initialProgressForQuality(DownloadQuality quality) {
    return quality.isTranscoded ? -1.0 : 0.0;
  }

  double _clampProgress(double progress) {
    if (progress <= 0) {
      return 0.0;
    }

    if (progress >= 1) {
      return 1.0;
    }

    return progress;
  }

  double _storedProgress(double progress) {
    return progress < 0 ? 0.0 : _clampProgress(progress);
  }

  Future<Set<String>> _relatedImageIds(AggregatedItem item) async {
    switch (item.type) {
      case 'Season':
        return (await _offlineRepo.getItems())
            .where((row) => row.itemId == item.id || row.seasonId == item.id)
            .map((row) => row.itemId)
            .toSet();

      case 'Series':
        return (await _offlineRepo.getItems())
            .where((row) => row.itemId == item.id || row.seriesId == item.id)
            .map((row) => row.itemId)
            .toSet();

      default:
        return {item.id};
    }
  }

  /// Byte-progress bookkeeping shared by fresh and adopted transfers: the
  /// per-item throttle and the transfer rate of original files. Returns null
  /// when this update should be dropped.
  ///
  /// The native engine reports its own rate and remaining time; when it does
  /// they win over the byte-sample estimate, which exists for the legacy
  /// engine. Samples are still recorded so a stalled transfer can be told
  /// apart from one that is merely quiet.
  DownloadProgress? _transferProgress({
    required String itemId,
    required String fileName,
    required DownloadQuality quality,
    required double progress,
    required int received,
    required int total,
    int? reportedBytesPerSecond,
    int? reportedEtaSeconds,
  }) {
    final now = DateTime.now();
    final tracksRate = !quality.isTranscoded && total > 0;
    if (tracksRate) {
      _transferRates
          .putIfAbsent(itemId, TransferRateTracker.new)
          .add(received, now);
      _rateRefreshTimer ??= Timer.periodic(
        const Duration(seconds: 2),
        (_) => _expireStaleRates(),
      );
    }
    // Publish when the bar moves a visible amount or every couple of
    // seconds, whichever comes first; large files gain less than 1% between
    // rate refreshes and the remaining-time row must still keep moving.
    final last = _lastPublished[itemId];
    if (progress >= 0 &&
        progress < 0.99 &&
        last != null &&
        progress - last.progress < 0.01 &&
        now.difference(last.at) < const Duration(seconds: 2)) {
      return null;
    }
    _lastPublished[itemId] = (progress: progress, at: now);

    var bytesPerSecond = reportedBytesPerSecond;
    var etaSeconds = _transcodeEtaSeconds[itemId] ?? reportedEtaSeconds;
    if (tracksRate) {
      final tracker = _transferRates[itemId]!;
      bytesPerSecond ??= tracker.bytesPerSecond;
      etaSeconds ??= tracker.etaSeconds(received, total);
    }
    return DownloadProgress(
      itemId: itemId,
      fileName: fileName,
      progress: progress,
      bytesReceived: received,
      quality: quality,
      etaSeconds: etaSeconds,
      // Dio reports -1 when the server sent no Content-Length.
      totalBytes: total > 0 ? total : 0,
      bytesPerSecond: bytesPerSecond,
    );
  }

  /// Clears the rate and remaining time of transfers that stopped receiving
  /// bytes, so a stalled connection does not keep showing its last speed.
  /// Progress callbacks only fire when data arrives, so this runs on a timer.
  void _expireStaleRates() {
    if (_transferRates.isEmpty) {
      _rateRefreshTimer?.cancel();
      _rateRefreshTimer = null;
      return;
    }
    final now = DateTime.now();
    var changed = false;
    for (final MapEntry(key: itemId, value: tracker)
        in _transferRates.entries) {
      final current = _activeDownloads[itemId];
      final lastSample = tracker.lastSampleAt;
      if (current == null ||
          current.bytesPerSecond == null ||
          lastSample == null ||
          now.difference(lastSample) < _rateStaleAfter) {
        continue;
      }
      _activeDownloads[itemId] = current.copyWith(clearRate: true);
      changed = true;
    }
    if (changed) notifyListeners();
  }

  double _calculateProgress({
    required int received,
    required int total,
    required int estimatedSize,
    required DownloadQuality quality,
  }) {
    if (total > 0) {
      return _clampProgress(received / total);
    }

    if (quality.isTranscoded) {
      return -1.0;
    }

    if (estimatedSize > 0) {
      return _clampProgress(received / estimatedSize);
    }

    return -1.0;
  }

  String _sanitizePath(String name) {
    return name.replaceAll(RegExp(r'[<>:"/\\|?*]'), '_').trim();
  }

  // An unmatched movie is named after its folder, year included.
  bool _nameEndsWithYear(AggregatedItem item) =>
      item.productionYear != null &&
      _sanitizePath(item.name).endsWith('(${item.productionYear})');

  String _buildSubFolder(AggregatedItem item) {
    switch (item.type) {
      case 'Movie':
        final year = item.productionYear;
        final title = _sanitizePath(item.name);
        return year == null || _nameEndsWithYear(item)
            ? 'Movies/$title'
            : 'Movies/$title ($year)';

      case 'Audio':
        final artist = _sanitizePath(
          item.albumArtist ??
              (item.artists.isNotEmpty ? item.artists.first : 'Unknown Artist'),
        );
        final album = _sanitizePath(item.album ?? 'Singles');
        return 'Music/$artist/$album';

      case 'AudioBook':
        final author = _sanitizePath(
          item.albumArtist ??
              (item.artists.isNotEmpty ? item.artists.first : 'Unknown Author'),
        );
        final collection = _sanitizePath(item.album ?? item.name);
        return 'Audiobooks/$author/$collection';

      case 'Book':
        return 'Books/${_sanitizePath(item.name)}';

      case 'Episode':
        final series = _sanitizePath(item.seriesName ?? 'Unknown Series');
        final season = item.parentIndexNumber;
        final seasonFolder = season != null
            ? 'Season ${season.toString().padLeft(2, '0')}'
            : 'Specials';
        return 'TV/$series/$seasonFolder';

      case 'MusicVideo':
        final artist =
            item.albumArtist ??
            (item.artists.isNotEmpty ? item.artists.first : null);
        return artist != null
            ? 'Music Videos/${_sanitizePath(artist)}'
            : 'Music Videos/${_sanitizePath(item.name)}';

      default:
        return 'Other/${_sanitizePath(item.name)}';
    }
  }

  String _buildFileName(AggregatedItem item, DownloadQuality quality) {
    final container = _getContainer(item, quality);
    switch (item.type) {
      case 'Audio':
      case 'AudioBook':
        final index = item.indexNumber;
        final prefix = index != null
            ? '${index.toString().padLeft(2, '0')} - '
            : '';
        return '$prefix${_sanitizePath(item.name)}.$container';

      case 'Episode':
        final s = item.parentIndexNumber;
        final e = item.indexNumber;
        final prefix = (s != null && e != null)
            ? 'S${s.toString().padLeft(2, '0')}E${e.toString().padLeft(2, '0')} - '
            : '';
        return '$prefix${_sanitizePath(item.name)}.$container';

      default:
        return '${_sanitizePath(item.name)}.$container';
    }
  }

  String _getContainer(AggregatedItem item, DownloadQuality quality) {
    if (item.type == 'Book') {
      final ext = BookReaderService.detectExtension(item);
      if (ext != null && ext.isNotEmpty) return ext.toLowerCase();
    }

    if (quality.isTranscoded) return quality.container;
    if (item.mediaSources.isNotEmpty) {
      final c = item.mediaSources.first['Container'] as String?;
      if (c != null && c.isNotEmpty) return c.toLowerCase();
    }
    return 'mkv';
  }

  Future<String?> _correctBookExtension(
    File savedFile,
    Response? response,
  ) async {
    final currentPath = savedFile.path;
    final currentExt = currentPath.contains('.')
        ? currentPath.substring(currentPath.lastIndexOf('.') + 1).toLowerCase()
        : '';

    String? detectedExt;

    if (response != null) {
      final disposition = response.headers.value('content-disposition');
      detectedExt = BookReaderService.extractExtensionFromContentDisposition(
        disposition,
      );

      if (detectedExt == null) {
        final contentType = response.headers.value('content-type');
        detectedExt = BookReaderService.extensionFromMime(contentType);
      }
    }

    if (detectedExt == null || detectedExt == currentExt) return null;
    if (!BookReaderService.supportedExtensions.contains(detectedExt))
      return null;

    final newPath = currentPath.contains('.')
        ? currentPath.replaceAll(RegExp(r'\.[^.]+$'), '.$detectedExt')
        : '$currentPath.$detectedExt';
    if (newPath == currentPath) return null;
    await savedFile.rename(newPath);
    return newPath;
  }

  Future<void> _populateOfflineAssets(
    AggregatedItem item, {
    ServerDownloadTicket? serverTicket,
  }) async {
    final serverArtwork = serverTicket == null
        ? null
        : await _downloadServerArtwork(item, serverTicket);
    if (serverTicket == null) await _downloadImages(item);
    if (_usesAudioDownloadEndpoint(item)) {
      await _downloadLyrics(item);
    }
    await _ensureParentContainers(item);
    if (serverTicket != null && serverArtwork != null) {
      await _saveServerSeriesPoster(item, serverTicket, serverArtwork);
    }
  }

  Future<void> _runPostCompletionTasks({
    required AggregatedItem item,
    required String savePath,
    required Directory dir,
    required String fileName,
    ServerDownloadTicket? serverTicket,
  }) async {
    // Both engines finish here, so this is the one place a batch can be counted.
    _completedCount++;
    _completedSeries.add(item.type == 'Episode' ? item.seriesName : null);

    Future<void> runBestEffort(Future<void> task, Duration timeout) async {
      try {
        await task.timeout(timeout);
      } catch (_) {}
    }

    final extensionIndex = fileName.lastIndexOf('.');
    final fileNameBase = extensionIndex > 0
        ? fileName.substring(0, extensionIndex)
        : fileName;

    // Subtitles go first since iOS can suspend a backgrounded app before the
    // later steps get their turn.
    await runBestEffort(
      serverTicket == null
          ? _downloadExternalSubtitles(item, dir, fileNameBase)
          : _downloadServerSubtitles(item, serverTicket, dir, fileNameBase),
      const Duration(seconds: 30),
    );

    await runBestEffort(
      _populateOfflineAssets(item, serverTicket: serverTicket),
      const Duration(seconds: 30),
    );

    if (PlatformDetection.isIOS) {
      await runBestEffort(
        IosStorage.excludeFromBackup(savePath),
        const Duration(seconds: 10),
      );
    }

    if (PlatformDetection.isAndroid && _storagePath.isUsingMediaStore) {
      await runBestEffort(
        MediaStoreService.scanFile(savePath),
        const Duration(seconds: 5),
      );
    }

    // The plugin no longer posts its own, so this is the completion notice on
    // every platform. Held back to the last of a batch so a season reports once.
    if (_totalQueued <= 1 || _completedCount >= _totalQueued) {
      await runBestEffort(
        _notificationService.showComplete(
          itemName: _notificationLabel(item),
          batchTotal: _totalQueued > 1 ? _completedCount : 0,
          batchSeries: _completedSeries.length == 1
              ? _completedSeries.single
              : null,
        ),
        const Duration(seconds: 10),
      );
    }
  }

  String _newTaskId(String itemId) =>
      '$itemId::${DateTime.now().microsecondsSinceEpoch}';

  String? _itemIdForTask(bgd.Task task) {
    try {
      final meta = jsonDecode(task.metaData) as Map<String, dynamic>;
      return meta['itemId'] as String?;
    } catch (_) {
      return null;
    }
  }

  String? _savePathForTask(bgd.Task task) {
    try {
      final meta = jsonDecode(task.metaData) as Map<String, dynamic>;
      return meta['savePath'] as String?;
    } catch (_) {
      return null;
    }
  }

  Future<bgd.Task> _buildMediaTask({
    required String url,
    required _MediaDownloadContext ctx,
    required Map<String, String> headers,
  }) async {
    final (baseDirectory, directory, filename) = await splitDownloadPath(
      ctx.savePath,
    );
    final metaData = jsonEncode({
      'itemId': ctx.itemId,
      'quality': ctx.quality.name,
      'savePath': ctx.savePath,
    });
    final requiresWiFi = _prefs.get(UserPreferences.downloadWifiOnly);

    // Always a plain single-connection DownloadTask, which issues a direct
    // GET. ParallelDownloadTask first sends a HEAD request to size the file,
    // which Jellyfin rejects with 405 on its download and stream endpoints.
    //
    // A transcoded stream has an unknown length and no resume support, and a
    // retry would restart the whole server transcode, so errors surface to
    // the user instead of retrying automatically.
    final resumable = !ctx.quality.isTranscoded;
    return bgd.DownloadTask(
      taskId: _newTaskId(ctx.itemId),
      url: url,
      filename: filename,
      directory: directory,
      baseDirectory: baseDirectory,
      headers: headers,
      group: BackgroundDownloadCoordinator.mediaGroup,
      updates: bgd.Updates.statusAndProgress,
      requiresWiFi: requiresWiFi,
      retries: resumable ? 3 : 0,
      allowPause: resumable,
      metaData: metaData,
      displayName: ctx.displayName,
    );
  }

  /// Downloads [url] via the native background_downloader engine. Resolves
  /// with a synthesized dio [Response] on completion so the shared
  /// validation/fallback logic can stay engine-agnostic.
  Future<Response> _downloadWithPlugin(
    String url, {
    required AggregatedItem item,
    required DownloadQuality quality,
    required String savePath,
    required Map<String, String> headers,
    required CancelToken cancelToken,
    required _ProgressCallback onReceiveProgress,
  }) async {
    await _coordinator!.ensureInitialized();
    final ctx = _MediaDownloadContext(
      itemId: item.id,
      displayName: _notificationLabel(item),
      quality: quality,
      savePath: savePath,
      onReceiveProgress: onReceiveProgress,
    );
    final task = await _buildMediaTask(url: url, ctx: ctx, headers: headers);
    ctx.currentTaskId = task.taskId;
    _pluginContexts[item.id] = ctx;
    cancelToken.whenCancel
        .then((_) => bgd.FileDownloader().cancelTaskWithId(ctx.currentTaskId))
        .ignore();
    try {
      if (cancelToken.isCancelled) {
        throw cancelToken.cancelError ??
            DioException(
              type: DioExceptionType.cancel,
              requestOptions: RequestOptions(path: url),
            );
      }
      final enqueued = await bgd.FileDownloader().enqueue(task);
      if (!enqueued) {
        throw DioException(
          type: DioExceptionType.unknown,
          requestOptions: RequestOptions(path: url),
          message: 'Failed to enqueue background download',
        );
      }
      _armStartWatchdog(ctx);
      return await ctx.completer.future;
    } finally {
      if (identical(_pluginContexts[item.id], ctx)) {
        _pluginContexts.remove(item.id);
      }
    }
  }

  /// Downloads a transcoded [url] through the native Media3 Transformer,
  /// which rewrites the fragmented live transcode into a seekable MP4 as the
  /// bytes land. Resolves with a synthesized dio [Response] like the other
  /// engines, so validation and finalize stay engine-agnostic.
  Future<Response> _downloadWithTransmux(
    String url, {
    required String itemId,
    required String savePath,
    required Map<String, String> headers,
    required CancelToken cancelToken,
    required _ProgressCallback onReceiveProgress,
  }) async {
    // One transmux runs at a time. Wait for it rather than fall back, since
    // the other engines save the server's stream as-is, which can't seek.
    final transmux = Media3TransmuxDownloader.instance;
    while (transmux.isBusy && !cancelToken.isCancelled) {
      await Future.any([transmux.idle, cancelToken.whenCancel]);
      // The wait can be long, so the phone may have left Wi-Fi meanwhile.
      // Check cancellation again after the await so a cancel isn't reported as
      // a Wi-Fi failure.
      if (!cancelToken.isCancelled &&
          !await _checkWifiPolicy() &&
          !cancelToken.isCancelled) {
        throw DioException(
          type: DioExceptionType.unknown,
          requestOptions: RequestOptions(path: url),
          message: 'WiFi-only mode enabled. Connect to WiFi to download.',
        );
      }
    }
    if (cancelToken.isCancelled) {
      throw cancelToken.cancelError ??
          DioException(
            type: DioExceptionType.cancel,
            requestOptions: RequestOptions(path: url),
          );
    }
    final taskId = _newTaskId(itemId);
    cancelToken.whenCancel
        .then((_) => Media3TransmuxDownloader.instance.cancel(taskId))
        .ignore();
    try {
      final result = await Media3TransmuxDownloader.instance.start(
        taskId: taskId,
        url: url,
        headers: headers,
        outputPath: savePath,
        allowUntrustedTls: _prefs.get(UserPreferences.allowSelfSignedCerts),
        onBytesWritten: (bytes) => onReceiveProgress(bytes, -1),
      );
      if (result.wasReEncoded) {
        // The samples should pass straight through, so a device re-encode
        // means something upstream changed and is worth seeing in a report.
        debugPrint(
          'Transmux re-encoded instead of remuxing '
          '(video=${result.videoConversionProcess} '
          'audio=${result.audioConversionProcess})',
        );
      }
      // No content-length: the transmuxed file is legitimately a different
      // size than the stream that fed it.
      return Response(
        requestOptions: RequestOptions(path: url, method: 'GET'),
        statusCode: 200,
        headers: Headers()..set('content-type', 'video/mp4'),
      );
    } on TransmuxCancelledException {
      throw DioException(
        type: DioExceptionType.cancel,
        requestOptions: RequestOptions(path: url),
      );
    } on TransmuxFailedException catch (e) {
      throw DioException(
        type: DioExceptionType.unknown,
        requestOptions: RequestOptions(path: url),
        message: e.message,
      );
    }
  }

  /// Hands the download to the legacy engine when the native task never leaves
  /// the queue. The legacy engine is a plain in-process client, so it reaches
  /// the server whenever browsing does.
  ///
  /// Android only, because it reports a task as running before opening the
  /// connection, so one that stays queued really is stuck. iOS reports running
  /// on the first bytes, where a server still starting a transcode looks the
  /// same as a task that will never run.
  void _armStartWatchdog(_MediaDownloadContext ctx) {
    if (!PlatformDetection.isAndroid) return;
    // The scheduler starts a runnable task within seconds, so one still queued
    // after this is waiting on something that never arrives.
    Timer(const Duration(seconds: 20), () async {
      if (ctx.completer.isCompleted || ctx.sawStart) return;
      // Another download holds the concurrency slot, so this one is queued
      // behind it rather than blocked.
      if (_pluginContexts.values.any(
        (other) => other != ctx && other.sawStart,
      )) {
        _armStartWatchdog(ctx);
        return;
      }
      // Off WiFi in WiFi-only mode the task is waiting for the network the
      // user asked for, so leave it queued and look again later.
      if (!await _checkWifiPolicy()) {
        _armStartWatchdog(ctx);
        return;
      }
      if (ctx.completer.isCompleted || ctx.sawStart) return;
      ctx.completer.completeError(_NeverStartedException());
      unawaited(bgd.FileDownloader().cancelTaskWithId(ctx.currentTaskId));
    });
  }

  void _onTaskStatus(bgd.TaskStatusUpdate update) {
    final itemId = _itemIdForTask(update.task);
    if (itemId == null) return;
    ServerLog.downloads(
      '$itemId native task ${update.status.name}',
      error: update.exception?.description,
    );
    final ctx = _pluginContexts[itemId];
    if (ctx == null || update.task.taskId != ctx.currentTaskId) {
      _handleUnattendedTaskUpdate(itemId, update);
      return;
    }
    if (update.status != bgd.TaskStatus.enqueued) ctx.sawStart = true;
    switch (update.status) {
      case bgd.TaskStatus.complete:
        _completePluginDownload(ctx, update);
      case bgd.TaskStatus.notFound:
        _failPluginDownload(ctx, update, statusCode: 404);
      case bgd.TaskStatus.failed:
        final exception = update.exception;
        if (looksLikeTlsError(exception)) {
          if (!ctx.completer.isCompleted) {
            ctx.completer.completeError(_TlsRejectedException());
          }
          return;
        }
        final statusCode = switch (exception) {
          bgd.TaskHttpException(:final httpResponseCode)
              when httpResponseCode > 0 =>
            httpResponseCode,
          _ => update.responseStatusCode,
        };
        _failPluginDownload(ctx, update, statusCode: statusCode);
      case bgd.TaskStatus.canceled:
        if (!ctx.completer.isCompleted) {
          ctx.completer.completeError(
            DioException(
              type: DioExceptionType.cancel,
              requestOptions: RequestOptions(path: update.task.url),
            ),
          );
        }
      case bgd.TaskStatus.enqueued:
      case bgd.TaskStatus.running:
      case bgd.TaskStatus.paused:
      case bgd.TaskStatus.waitingToRetry:
        break;
    }
  }

  void _onTaskProgress(bgd.TaskProgressUpdate update) {
    final itemId = _itemIdForTask(update.task);
    if (itemId == null) return;
    final ctx = _pluginContexts[itemId];
    if (ctx == null || update.task.taskId != ctx.currentTaskId) return;
    final progress = update.progress;
    // Negative values are the plugin's failed/paused/retrying sentinels.
    if (progress < 0 || progress > 1) return;
    final expected = update.expectedFileSize;
    if (expected > 0) {
      ctx.onReceiveProgress(
        (progress * expected).round(),
        expected,
        bytesPerSecond: update.hasNetworkSpeed
            ? (update.networkSpeed * 1000 * 1000).round()
            : null,
        etaSeconds: update.hasTimeRemaining
            ? update.timeRemaining.inSeconds
            : null,
      );
    }
  }

  void _completePluginDownload(
    _MediaDownloadContext ctx,
    bgd.TaskStatusUpdate update,
  ) {
    if (ctx.completer.isCompleted) return;
    final headers = Headers();
    final responseHeaders = update.responseHeaders;
    final contentType = update.mimeType ?? responseHeaders?['content-type'];
    if (contentType != null && contentType.isNotEmpty) {
      headers.set('content-type', contentType);
    }
    final disposition = responseHeaders?['content-disposition'];
    if (disposition != null && disposition.isNotEmpty) {
      headers.set('content-disposition', disposition);
    }
    // Deliberately no content-length header: the byte count reconstructed
    // from fractional progress updates is approximate, so an exact-match
    // validation against Content-Length would produce false failures.
    ctx.completer.complete(
      Response(
        requestOptions: RequestOptions(path: update.task.url, method: 'GET'),
        statusCode: update.responseStatusCode ?? 200,
        headers: headers,
      ),
    );
  }

  void _failPluginDownload(
    _MediaDownloadContext ctx,
    bgd.TaskStatusUpdate update, {
    int? statusCode,
  }) {
    if (ctx.completer.isCompleted) return;
    final url = update.task.url;
    final hasStatus = statusCode != null && statusCode > 0;
    ctx.completer.completeError(
      DioException(
        type: hasStatus
            ? DioExceptionType.badResponse
            : DioExceptionType.unknown,
        requestOptions: RequestOptions(path: url),
        message: update.exception?.description,
        response: hasStatus
            ? Response(
                requestOptions: RequestOptions(path: url),
                statusCode: statusCode,
              )
            : null,
      ),
    );
  }

  /// Handles a status update for a media task no live download is awaiting:
  /// a task from a previous app run (finished while the app was dead, or
  /// rescheduled by the plugin at startup) or from before a server switch.
  void _handleUnattendedTaskUpdate(String itemId, bgd.TaskStatusUpdate update) {
    switch (update.status) {
      case bgd.TaskStatus.complete:
        unawaited(_finalizeUnattendedDownload(itemId, update.task));
      case bgd.TaskStatus.failed:
      case bgd.TaskStatus.notFound:
        unawaited(() async {
          final savePath = _savePathForTask(update.task);
          if (savePath != null) {
            try {
              await _deleteFileArtifacts(savePath);
            } catch (_) {}
          }
          await _failUnattended(
            itemId,
            friendlyDownloadFailure(update.exception?.description),
          );
          await bgd.FileDownloader().database.deleteRecordWithId(
            update.task.taskId,
          );
          notifyListeners();
        }());
      case bgd.TaskStatus.canceled:
        unawaited(
          bgd.FileDownloader().database.deleteRecordWithId(update.task.taskId),
        );
      case bgd.TaskStatus.enqueued:
      case bgd.TaskStatus.running:
      case bgd.TaskStatus.paused:
      case bgd.TaskStatus.waitingToRetry:
        break;
    }
  }

  /// Records the failure of a transfer nothing in this process is waiting on.
  Future<void> _failUnattended(String itemId, String error) async {
    await _offlineRepo.updateUnfinishedDownload(itemId, 3, error: error);
    await _offlineRepo.failStartedDownload(itemId, error);
  }

  /// Makes the file at [savePath] the item's download, then deletes the copy
  /// it takes over from.
  Future<void> _completeDownload(String itemId, String savePath) async {
    final fileSize = await File(savePath).length();
    final row = await _offlineRepo.getItem(itemId);
    final replaced = row?.downloadStatus == 2 ? row : null;
    final started = replaced == null
        ? null
        : await _offlineRepo.getStartedDownload(itemId);
    await _offlineRepo.completeDownload(
      itemId,
      path: savePath,
      fileSize: fileSize,
      replacement: started == null
          ? const DownloadedItemsCompanion()
          : DownloadedItemsCompanion(
              metadataJson: Value(_replacementMetadata(started, replaced!)),
              qualityPreset: Value(started.qualityPreset),
              downloadSource: Value(started.downloadSource),
            ),
    );
    final oldPath = replaced?.localFilePath;
    if (oldPath == null || oldPath == savePath) return;
    try {
      await _deleteFileArtifacts(oldPath);
    } catch (e) {
      ServerLog.downloads(
        '$itemId old copy not deleted',
        level: ServerLogLevel.warning,
        error: e,
      );
    }
  }

  /// The new copy's details, with the watched state and rating the old one has
  /// collected since the download started.
  String _replacementMetadata(QueuedDownload started, DownloadedItem replaced) {
    final metadata = jsonDecode(started.metadataJson) as Map<String, dynamic>;
    final userData = replaced.parsedMetadata['UserData'];
    if (userData != null) metadata['UserData'] = userData;
    return jsonEncode(metadata);
  }

  /// Validates a finished file on disk and flips its drift row to complete.
  /// Throws when validation fails.
  Future<void> _persistCompletedFile(
    String itemId,
    String savePath,
    DownloadQuality quality,
  ) async {
    final file = File(savePath);
    final row = await _offlineRepo.getItem(itemId);
    await _validateDownloadedFile(
      file,
      quality,
      bytesReceived: 0,
      runtime: row == null ? null : AggregatedItem.fromOffline(row).runtime,
    );
    await _completeDownload(itemId, savePath);
    final completed = await _offlineRepo.getItem(itemId);
    if (completed == null) return;
    unawaited(
      _runPostCompletionTasks(
        item: AggregatedItem.fromOffline(completed),
        savePath: savePath,
        dir: file.parent,
        fileName: file.uri.pathSegments.last,
      ),
    );
  }

  /// Finalizes a media download that completed without a live
  /// [_MediaDownloadContext] (app was killed or the service was replaced):
  /// validates the file and flips the drift row to complete.
  Future<void> _finalizeUnattendedDownload(String itemId, bgd.Task task) async {
    String? savePath;
    try {
      savePath = _savePathForTask(task) ?? await task.filePath();
      final row = await _offlineRepo.getItem(itemId);
      if (row == null) {
        // Deleted while it was downloading.
        await _deleteFileArtifacts(savePath);
        return;
      }
      final started = await _offlineRepo.getStartedDownload(itemId);
      if (row.downloadStatus == 2 && started == null) return;
      final quality = DownloadQuality.fromName(
        started?.qualityPreset ?? row.qualityPreset,
      );
      await _persistCompletedFile(itemId, savePath, quality);
      _removeFromSavedQueue(itemId);
      notifyListeners();
    } catch (e) {
      if (savePath != null) {
        try {
          await _deleteFileArtifacts(savePath);
        } catch (_) {}
      }
      await _failUnattended(itemId, e.toString());
      notifyListeners();
    } finally {
      await bgd.FileDownloader().database.deleteRecordWithId(task.taskId);
    }
  }

  bool _hasAuthToken() {
    final token = _client.accessToken;
    return token != null && token.isNotEmpty;
  }

  bool _isGuardTimeoutCancel(DioException e) {
    final raw = e.error;
    return raw is String && raw == LegacyDownloadEngine.guardCancelReason;
  }

  bool _supportsTranscodedDownload(String? type) {
    return type == 'Movie' ||
        type == 'Episode' ||
        type == 'MusicVideo' ||
        type == 'Video';
  }

  Map<String, String> _buildAuthHeaders() {
    final token = _client.accessToken;
    if (token == null || token.isEmpty) {
      return const {};
    }
    if (_client.serverType == ServerType.plex) return {'X-Plex-Token': token};

    return {
      'X-Emby-Token': token,
      'Authorization': 'MediaBrowser Token="$token"',
    };
  }

  /// Follows the server's own transcode job for a running download, turning
  /// its completion percentage and clock into the progress and ETA the UI
  /// shows. The endpoint only exists where the Moonfin plugin is installed,
  /// so the first failed read stops the polling and the download keeps the
  /// indeterminate label.
  void _startTranscodeStatusPolling(String itemId, String playSessionId) {
    _transcodeStatusTimers.remove(itemId)?.cancel();
    _transcodeStatusTimers[itemId] = Timer.periodic(
      const Duration(seconds: 4),
      (timer) async {
        try {
          final response = await _downloadDio.get<List<dynamic>>(
            '${_client.baseUrl}/Moonfin/Transcodes/Mine',
            options: Options(
              headers: {
                ..._buildDownloadRequestHeaders(),
                'Accept': 'application/json',
              },
              responseType: ResponseType.json,
            ),
          );
          final job = (response.data ?? const <dynamic>[])
              .whereType<Map<String, dynamic>>()
              .where((j) => j['PlaySessionId'] == playSessionId)
              .firstOrNull;
          if (job == null) return;
          _applyTranscodeStatus(itemId, job);
        } catch (_) {
          timer.cancel();
          _transcodeStatusTimers.remove(itemId);
        }
      },
    );
  }

  void _applyTranscodeStatus(String itemId, Map<String, dynamic> job) {
    final percent = (job['CompletionPercentage'] as num?)?.toDouble();
    final positionTicks = (job['PositionTicks'] as num?)?.toInt();
    final runtimeTicks = (job['RuntimeTicks'] as num?)?.toInt();
    final start = parseServerDate(job['StartTime']);
    final elapsed = start == null
        ? null
        : DateTime.now().toUtc().difference(start.toUtc()).inSeconds;

    // The transcode's media position over its wall clock gives the encode
    // speed, and the remaining media over that speed gives the ETA. The
    // percentage based estimate stands in when position is not usable.
    int? eta;
    if (positionTicks != null &&
        runtimeTicks != null &&
        positionTicks > 0 &&
        runtimeTicks > positionTicks &&
        elapsed != null &&
        elapsed > 0) {
      final ticksPerSecond = positionTicks / elapsed;
      eta = ((runtimeTicks - positionTicks) / ticksPerSecond).round();
    } else if (percent != null &&
        percent > 0 &&
        elapsed != null &&
        elapsed > 0) {
      eta = (elapsed * (100 - percent) / percent).round();
    }

    if (percent == null && eta == null) return;

    if (percent != null) {
      // The encode reaching the end is not the transfer reaching the end, so
      // the bar is held just short of the finalizing threshold until the
      // bytes themselves finish.
      _serverTranscodeProgress[itemId] = (percent / 100).clamp(0.0, 0.98);
    }
    if (eta != null && eta >= 0) {
      _transcodeEtaSeconds[itemId] = eta;
    }

    final current = _activeDownloads[itemId];
    if (current == null || current.isComplete || current.error != null) {
      return;
    }
    _activeDownloads[itemId] = current.copyWith(
      progress: _serverTranscodeProgress[itemId],
      etaSeconds: _transcodeEtaSeconds[itemId],
    );
    notifyListeners();
  }

  Map<String, String> _buildDownloadRequestHeaders() => {
    'Accept': 'application/octet-stream',
    'User-Agent': serverUserAgent,
    ..._buildAuthHeaders(),
  };

  bool _usesAudioDownloadEndpoint(AggregatedItem item) {
    final mediaType = item.rawData['MediaType'] as String?;
    return item.type == 'Audio' ||
        item.type == 'AudioBook' ||
        mediaType == 'Audio';
  }

  bool _shouldRetryWithFallback(
    AggregatedItem item,
    DownloadQuality quality,
    DioException error,
  ) {
    if (error.type == DioExceptionType.cancel || _isFullDisk(error)) {
      return false;
    }

    // A 5xx came from the server itself, so the alternate endpoint reaches the
    // same failure a round trip later. The proxy trouble this fallback is for
    // arrives with no status at all.
    final status = error.response?.statusCode;
    if (status != null && status >= 500) {
      return false;
    }

    if (item.type == 'Book') {
      return true;
    }

    return !quality.isTranscoded;
  }

  /// The server's own download registry, when its client has one (Silo:
  /// [ServerDownloadsApi]). Downloads then ask the server for the file
  /// instead of building Jellyfin's URLs.
  ServerDownloadsApi? get _serverDownloads {
    final client = _client;
    final online = client is ConnectivityAwareMediaServerClient
        ? client.onlineClient
        : client;
    return online is ServerDownloadsProvider
        ? (online as ServerDownloadsProvider).serverDownloads
        : null;
  }

  ServerDownloadRequest _serverDownloadRequest(
    AggregatedItem item,
    DownloadQuality quality, {
    String? mediaSourceId,
  }) => ServerDownloadRequest(
    itemId: item.id,
    seriesId: item.type == 'Episode' ? item.seriesId : null,
    mediaSourceId: mediaSourceId ?? _primaryMediaSourceId(item),
    maxVideoBitrate: quality.videoBitRate,
    maxWidth: quality.maxWidth,
  );

  /// Tells the server the device no longer holds [itemIds]. Best effort: the
  /// local files are already gone, and a server that can't be reached keeps
  /// an entry the device doesn't need.
  void _forgetOnServer(Iterable<String> itemIds) {
    final server = _serverDownloads;
    final ids = itemIds.toList();
    if (server == null || ids.isEmpty) return;
    unawaited(
      server.downloadsRemoved(ids).catchError((Object e) {
        debugPrint('[Download] Server could not forget $ids: $e');
      }),
    );
  }

  String? _primaryMediaSourceId(AggregatedItem item) {
    final id = item.mediaSources.isNotEmpty
        ? item.mediaSources.first['Id']?.toString()
        : null;
    // A channel item's lone placeholder source fails every download endpoint
    // when named, while the server finds the real file on its own without it.
    if (MediaStreamResolver.isStreamlessStaticSource(item.rawData, id)) {
      return null;
    }
    return id;
  }

  String _encodeQuery(Map<String, String> params) {
    return params.entries
        .map(
          (e) =>
              '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}',
        )
        .join('&');
  }

  Map<String, String> _baseDownloadParams(
    AggregatedItem item, {
    bool isStatic = false,
    bool includeMediaSourceId = true,
  }) {
    final mediaSourceId = _primaryMediaSourceId(item);
    return <String, String>{
      if (isStatic) 'Static': 'true',
      if (includeMediaSourceId && mediaSourceId != null)
        'MediaSourceId': mediaSourceId,
      if (_client.accessToken != null)
        _client.serverType.tokenQueryParam: _client.accessToken!,
    };
  }

  String _buildDirectItemFileUrl(AggregatedItem item) {
    final query = _encodeQuery(_baseDownloadParams(item));
    return '${_client.baseUrl}/Items/${mediaSourceItemId(item)}/File${query.isEmpty ? '' : '?$query'}';
  }

  String _buildStaticVideoStreamUrl(String itemId, AggregatedItem item) {
    final query = _encodeQuery(_baseDownloadParams(item, isStatic: true));
    return '${_client.baseUrl}/Videos/$itemId/stream?$query';
  }

  List<String> _buildDownloadFallbackUrls(
    AggregatedItem item, {
    required String primaryUrl,
  }) {
    // The other routes are all Jellyfin's.
    if (_client.serverType == ServerType.plex) return const [];
    final candidates = <String>[
      if (item.type == 'Book')
        ...BookReaderService.buildDownloadUris(
          _client,
          item,
        ).map((u) => u.toString())
      else ...[
        if (_usesAudioDownloadEndpoint(item))
          _buildAudioDownloadUrl(item.id, item),
        _buildDirectItemDownloadUrl(item),
        _buildDirectItemFileUrl(item),
        _buildStaticVideoStreamUrl(item.id, item),
      ],
    ];

    final fallbackUrls = <String>[];
    final primary = Uri.parse(primaryUrl).toString();
    final seen = <String>{primary};
    for (final candidate in candidates) {
      final normalized = Uri.parse(candidate).toString();
      if (seen.add(normalized)) {
        fallbackUrls.add(normalized);
      }
    }

    return fallbackUrls;
  }

  String _friendlyDioError(DioException e) {
    final status = e.response?.statusCode;
    if (status == 403) {
      return 'Download forbidden (403). Retried alternate endpoints but access was denied.';
    }
    if (status == 401) {
      return 'Download unauthorized (401). Please re-login and try again.';
    }
    if (status == 404) {
      return 'Download source not found (404). The file may no longer be available.';
    }
    if (e.error is FileSystemException) {
      return friendlyDownloadFailure(e.error.toString());
    }
    if (e.message case final message? when (status ?? 0) >= 400) return message;
    return friendlyDownloadFailure(e.message);
  }

  String _friendlyGenericError(Object e) {
    if (e is TimeoutException) {
      return 'Download timed out while waiting for transfer completion.';
    }
    if (e is FileSystemException) {
      return friendlyDownloadFailure(e.toString());
    }
    return e.toString();
  }

  Future<Uint8List> _readPrefix(File file, {int maxBytes = 512}) async {
    final length = await file.length();
    final toRead = length < maxBytes ? length : maxBytes;
    final chunks = await file.openRead(0, toRead).toList();
    return Uint8List.fromList(chunks.expand((c) => c).toList(growable: false));
  }

  bool _looksLikeTextPayload(Uint8List bytes) {
    if (bytes.isEmpty) {
      return false;
    }

    final sample = String.fromCharCodes(bytes).toLowerCase();
    return sample.contains('<html') ||
        sample.contains('<!doctype') ||
        sample.contains('{"error"') ||
        sample.contains('cloudflare') ||
        sample.contains('nginx') ||
        sample.contains('forbidden') ||
        sample.contains('unauthorized');
  }

  bool _hasMp4Signature(Uint8List bytes) {
    if (bytes.length < 12) {
      return false;
    }

    for (var i = 0; i <= bytes.length - 4 && i < 32; i++) {
      if (bytes[i] == 0x66 &&
          bytes[i + 1] == 0x74 &&
          bytes[i + 2] == 0x79 &&
          bytes[i + 3] == 0x70) {
        return true;
      }
    }

    return false;
  }

  bool _signatureMatchesExtension(Uint8List bytes, String ext) {
    switch (ext) {
      case 'mp4':
      case 'm4v':
      case 'm4a':
        return _hasMp4Signature(bytes);
      case 'mkv':
      case 'webm':
        return bytes.length >= 4 &&
            bytes[0] == 0x1A &&
            bytes[1] == 0x45 &&
            bytes[2] == 0xDF &&
            bytes[3] == 0xA3;
      case 'mp3':
        return (bytes.length >= 3 &&
                bytes[0] == 0x49 &&
                bytes[1] == 0x44 &&
                bytes[2] == 0x33) ||
            (bytes.length >= 2 &&
                bytes[0] == 0xFF &&
                (bytes[1] & 0xE0) == 0xE0);
      case 'flac':
        return bytes.length >= 4 &&
            bytes[0] == 0x66 &&
            bytes[1] == 0x4C &&
            bytes[2] == 0x61 &&
            bytes[3] == 0x43;
      case 'ogg':
      case 'opus':
        return bytes.length >= 4 &&
            bytes[0] == 0x4F &&
            bytes[1] == 0x67 &&
            bytes[2] == 0x67 &&
            bytes[3] == 0x53;
      case 'wav':
        return bytes.length >= 12 &&
            bytes[0] == 0x52 &&
            bytes[1] == 0x49 &&
            bytes[2] == 0x46 &&
            bytes[3] == 0x46 &&
            bytes[8] == 0x57 &&
            bytes[9] == 0x41 &&
            bytes[10] == 0x56 &&
            bytes[11] == 0x45;
      case 'pdf':
        return bytes.length >= 5 &&
            bytes[0] == 0x25 &&
            bytes[1] == 0x50 &&
            bytes[2] == 0x44 &&
            bytes[3] == 0x46 &&
            bytes[4] == 0x2D;
      case 'epub':
      case 'cbz':
      case 'zip':
        return bytes.length >= 4 &&
            bytes[0] == 0x50 &&
            bytes[1] == 0x4B &&
            bytes[2] == 0x03 &&
            bytes[3] == 0x04;
      case 'cbr':
        return bytes.length >= 7 &&
            bytes[0] == 0x52 &&
            bytes[1] == 0x61 &&
            bytes[2] == 0x72 &&
            bytes[3] == 0x21 &&
            bytes[4] == 0x1A &&
            bytes[5] == 0x07;
      default:
        return true;
    }
  }

  Future<void> _validateDownloadedFile(
    File file,
    DownloadQuality quality, {
    required int bytesReceived,
    Response? response,
    Duration? runtime,
  }) async {
    if (!await file.exists()) {
      throw StateError('Downloaded file is missing on disk');
    }

    final fileSize = await file.length();
    if (fileSize <= 0) {
      throw StateError('Downloaded file is empty (0 bytes)');
    }

    final contentType = response?.headers.value('content-type')?.toLowerCase();
    if (contentType != null &&
        (contentType.startsWith('text/') ||
            contentType.contains('application/json') ||
            contentType.contains('text/html'))) {
      throw StateError(
        'Download returned non-media content-type: $contentType',
      );
    }

    final contentLength = response?.headers.value('content-length');
    if (contentLength != null) {
      final parsedLength = int.tryParse(contentLength);
      if (parsedLength != null &&
          parsedLength > 0 &&
          bytesReceived > 0 &&
          bytesReceived != parsedLength) {
        throw StateError(
          'Downloaded bytes do not match Content-Length (received=$bytesReceived expected=$parsedLength)',
        );
      }
    }

    final prefix = await _readPrefix(file);
    if (_looksLikeTextPayload(prefix)) {
      throw StateError(
        'Downloaded content appears to be an HTML/text error payload',
      );
    }

    final ext = file.path.contains('.')
        ? file.path.split('.').last.toLowerCase()
        : '';
    if (ext.isNotEmpty && !_signatureMatchesExtension(prefix, ext)) {
      throw StateError(
        'Downloaded file signature does not match extension .$ext',
      );
    }

    if (quality.isTranscoded &&
        !_signatureMatchesExtension(prefix, quality.container)) {
      throw StateError(
        'Transcoded file signature does not match expected container ${quality.container}',
      );
    }

    if (quality.isTranscoded && runtime != null) {
      final downloaded = await readMp4Duration(file);
      if (downloaded != null &&
          transcodeEndedEarly(downloaded: downloaded, runtime: runtime)) {
        throw StateError(
          'Transcode ended early (${downloaded.inSeconds} s of ${runtime.inSeconds} s)',
        );
      }
    }
  }

  String _buildAudioDownloadUrl(String itemId, AggregatedItem item) {
    final query = _encodeQuery(_baseDownloadParams(item, isStatic: true));
    return '${_client.baseUrl}/Audio/$itemId/stream?$query';
  }

  String _buildDirectItemDownloadUrl(AggregatedItem item) {
    if (_client.serverType == ServerType.plex) {
      final part = item.mediaSources.firstOrNull?['DirectStreamUrl'];
      final query = _encodeQuery({
        'download': '1',
        ..._baseDownloadParams(item, includeMediaSourceId: false),
      });
      return '${_client.baseUrl}$part?$query';
    }
    // Emby picks the version from MediaSourceId, not from the path.
    final query = _encodeQuery(
      _baseDownloadParams(
        item,
        includeMediaSourceId: item.mediaSources.length > 1,
      ),
    );
    return '${_client.baseUrl}/Items/${mediaSourceItemId(item)}/Download${query.isEmpty ? '' : '?$query'}';
  }

  String _buildDownloadUrl(
    String itemId,
    AggregatedItem item,
    DownloadQuality quality, {
    String? playSessionId,
    int? audioStreamIndex,
  }) {
    if (!quality.isTranscoded || !_supportsTranscodedDownload(item.type)) {
      return _buildDirectItemDownloadUrl(item);
    }

    final baseUrl = _client.baseUrl;
    final params = _baseDownloadParams(item);

    params['Static'] = 'false';
    final server = GetIt.instance<ServerRepository>().getServer(_serverId);
    final features = FeatureDetector(
      serverType: _client.serverType,
      serverVersion: server?.version ?? '',
    );
    params.addAll(
      downloadVideoParams(
        skipsDisabledAv1Encoding: features.skipsDisabledAv1Encoding,
      ),
    );
    params['audioCodec'] = quality.audioCodec;
    if (quality.videoBitRate != null) {
      params['videoBitRate'] = quality.videoBitRate.toString();
    }
    if (quality.audioBitRate != null) {
      params['audioBitRate'] = quality.audioBitRate.toString();
    }
    if (quality.maxWidth != null) {
      params['maxWidth'] = quality.maxWidth.toString();
    }
    params['container'] = quality.container;
    if (quality.audioChannels != null) {
      params['audioChannels'] = quality.audioChannels.toString();
    }
    final audioIndex = transcodeAudioStreamIndex(
      item,
      audioStreamIndex,
      _prefs,
    );
    if (audioIndex != null) params['AudioStreamIndex'] = audioIndex.toString();
    if (playSessionId != null) {
      params['PlaySessionId'] = playSessionId;
      params['DeviceId'] = _client.deviceInfo.id;
    }

    final query = _encodeQuery(params);
    return '$baseUrl/Videos/$itemId/stream?$query';
  }

  Future<AggregatedItem> _ensureFullItem(AggregatedItem item) async {
    // Items from row queries are missing fields like Overview and Chapters,
    // so always fetch the full item before persisting its metadata. This copy
    // names trickplay because once the item is offline there's no route left
    // to ask for it.
    try {
      final data = await _client.itemsApi.getItem(
        item.id,
        fields: kOfflineItemFields,
      );
      return AggregatedItem(
        id: item.id,
        serverId: item.serverId,
        rawData: data,
      );
    } catch (_) {
      if (!PlatformDetection.isWeb && await _serverIsGone()) {
        throw const _MustWaitException(DownloadWait.server);
      }
      if (item.mediaSources.isNotEmpty) return item;
      rethrow;
    }
  }

  /// See [FeatureDetector.supportsTranscodedDownloads].
  bool get canDownloadTranscoded =>
      _client.features.supportsTranscodedDownloads;

  /// The qualities the server makes for this account, Original first.
  Future<List<DownloadQuality>> offeredQualities() async {
    if (!canDownloadTranscoded) return const [DownloadQuality.original];
    final server = _serverDownloads;
    if (server == null) return DownloadQuality.values;
    try {
      return [
        for (final quality in DownloadQuality.values)
          if (!quality.isTranscoded ||
              await server.convertsDownloadsAt(quality.videoBitRate!))
            quality,
      ];
    } catch (_) {
      // The download asks the server again when it starts and explains a
      // refusal.
      return DownloadQuality.values;
    }
  }

  /// [mediaSourceId] picks one version of a multi-version item, the server's
  /// default when null. [audioStreamIndex] picks the audio track a transcode
  /// keeps, the audio language settings' choice when null. [ownerId] is the
  /// page a batch was started from.
  Future<void> downloadItem(
    AggregatedItem item, {
    DownloadQuality quality = DownloadQuality.original,
    DownloadSource source = DownloadSource.manual,
    String? mediaSourceId,
    int? audioStreamIndex,
    String? ownerId,
  }) {
    if (!canDownloadTranscoded) quality = DownloadQuality.original;
    // Browser downloads are delegated to the platform and do not have a
    // process-owned transfer to schedule.
    if (PlatformDetection.isWeb) {
      return _downloadItemNow(
        item,
        quality: quality,
        source: source,
        mediaSourceId: mediaSourceId,
        audioStreamIndex: audioStreamIndex,
      );
    }

    if (_cancelAllRequested) {
      if (_canClearCancelAllGate()) {
        _cancelAllRequested = false;
      } else {
        return Future.value();
      }
    }

    final pending = _pendingDownloadByItemId[item.id];
    if (pending != null) return pending.completer.future;

    final active = _activeDownloads[item.id];
    if (active != null && active.isInFlight) return Future.value();

    final queued = _QueuedDownload(
      item,
      quality,
      source,
      mediaSourceId,
      audioStreamIndex,
      ownerId: ownerId,
    );
    ServerLog.downloads(
      '${item.id} queued (${quality.name}, ${source.name})',
    );
    _saveToQueue(queued);
    _enqueue(queued);
    _drainDownloadQueue();
    return queued.completer.future;
  }

  void _enqueue(_QueuedDownload queued) {
    final item = queued.item;
    _sources[item.id] = queued.source;
    _pendingDownloadByItemId[item.id] = queued;
    final place = _pendingDownloads.indexWhere(
      (other) => other.order > queued.order,
    );
    _pendingDownloads.insert(
      place < 0 ? _pendingDownloads.length : place,
      queued,
    );
    // List the queued item immediately so download lists can show (and
    // cancel) it while it waits for a free concurrency slot. The real
    // progress entry replaces this placeholder once the transfer starts.
    _activeDownloads[item.id] = DownloadProgress(
      itemId: item.id,
      fileName: item.name,
      quality: queued.quality,
      isQueued: true,
    );
    notifyListeners();
  }

  Future<void> _downloadItemNow(
    AggregatedItem item, {
    DownloadQuality quality = DownloadQuality.original,
    DownloadSource source = DownloadSource.manual,
    String? mediaSourceId,
    int? audioStreamIndex,
  }) async {
    // Plex items don't name their server, and a row without one never syncs
    // its offline progress back.
    if (item.serverId.isEmpty) {
      item = AggregatedItem(
        id: item.id,
        serverId: _serverId,
        rawData: item.rawData,
      );
    }
    if (PlatformDetection.isWeb) {
      try {
        final fullItem = withPreferredMediaSource(
          await _ensureFullItem(item),
          mediaSourceId,
        );
        final serverDownloads = _serverDownloads;
        if (serverDownloads != null) {
          final link = await serverDownloads.browserDownloadUrl(
            _serverDownloadRequest(
              fullItem,
              quality,
              mediaSourceId: mediaSourceId,
            ),
          );
          if (link == null) {
            throw const ServerDownloadRefused(
              'This server offers only the original file to a browser.',
            );
          }
          triggerBrowserDownload(
            link.toString(),
            _buildFileName(fullItem, quality),
          );
          return;
        }
        final url = _buildDownloadUrl(
          item.id,
          fullItem,
          quality,
          audioStreamIndex: audioStreamIndex,
        );
        final fileName = _buildFileName(fullItem, quality);
        triggerBrowserDownload(url, fileName);
      } catch (e) {
        _emitError('Download failed: ${item.name} (${e.toString()})');
      }
      return;
    }
    if (_cancelAllRequested) {
      if (_canClearCancelAllGate()) {
        _cancelAllRequested = false;
      } else {
        return;
      }
    }
    // An entry with an error is a finished, failed download, so clear it and
    // let Retry start over. Anything else is genuinely in flight or complete
    // and must not be restarted. A queued placeholder is neither: it is left
    // in place and overwritten with real progress once the transfer starts.
    final existing = _activeDownloads[item.id];
    if (existing != null && existing.error == null && !existing.isQueued) {
      return;
    }
    if (existing != null && !existing.isQueued) {
      _activeDownloads.remove(item.id);
    }
    if (_cancelAllRequested) {
      if (_canClearCancelAllGate()) {
        _cancelAllRequested = false;
      } else {
        return;
      }
    }

    // Reuses the token registered when the item left the scheduler queue (see
    // [_runQueuedDownload]) so cancellation also works before the transfer
    // starts, then hands the same token to whichever engine runs.
    final cancelToken = _cancelTokens[item.id] ??= CancelToken();

    // Cancellation during preparation: nothing of this download is on disk
    // yet, so dropping the queued placeholder is the entire cleanup.
    bool preparationCancelled() {
      if (!cancelToken.isCancelled) return false;
      _activeDownloads.remove(item.id);
      _cancelTokens.remove(item.id);
      notifyListeners();
      return true;
    }

    String? savePath;
    ServerDownloadTicket? serverTicket;
    // What the transfer engines see. A server-prepared file (Silo) is a whole
    // file with a known size that resumes like an original, whatever quality
    // was asked for, so the engines treat it as one.
    var transferQuality = quality;
    // False until the destination is known; the native engine stages its
    // temp file on internal storage, so a removable destination stays on the
    // direct-writing legacy engine (see [StoragePathService.isOnRemovableStorage]).
    var destinationOnRemovableStorage = false;
    // Decided once the full item is known. When the transmux engine runs,
    // no native side posts notifications, so the local notification path
    // has to stay on regardless of what the plugin engine would have done.
    var useTransmuxEngine = false;
    bool pluginOwnsNotifications() =>
        !useTransmuxEngine &&
        _pluginNotificationsFor(
          transferQuality,
          destinationOnRemovableStorage: destinationOnRemovableStorage,
        );
    bool pluginReportsFailures() =>
        pluginOwnsNotifications() &&
        BackgroundDownloadCoordinator.reportsFailures;
    Timer? activityHeartbeat;
    String? activityPlaySessionId;
    String? activityMediaSourceId;
    var activityResumeTicks = 0;

    if (!await _checkWifiPolicy()) {
      throw const _MustWaitException(DownloadWait.wifi);
    }
    if (preparationCancelled()) return;

    var storageNeed = (bytes: 0, growth: 0);

    /// Sends the download back to the queue unless the failure is its own.
    Future<void> waitInstead(Object error) async {
      final reason = await _waitAfterFailure(error);
      if (reason == null || cancelToken.isCancelled) return;
      await _discardUnfinished(item.id, savePath);
      if (serverTicket != null) _forgetOnServer([item.id]);
      throw reason.isStorage
          ? await _waitForMoreSpace(item.id, storageNeed)
          : _MustWaitException(reason);
    }

    try {
      final loadedItem = await _ensureFullItem(item);
      // With no version picked the first one is downloaded, so what's saved
      // has to describe that one too.
      final fullItem = withPreferredMediaSource(
        loadedItem,
        mediaSourceId ?? _primaryMediaSourceId(loadedItem),
      );
      if (preparationCancelled()) return;
      // Before anything that notifies: iOS drops notifications, the plugin's
      // included, until the user has answered the permission prompt.
      await _notificationService.requestPermissionIfNeeded();
      if (preparationCancelled()) return;
      final estimatedSize = estimateDownloadSizeBytes(fullItem, quality);
      final keptCopy = await _finishedCopy(item);
      storageNeed = (
        bytes: estimatedSize,
        growth: estimatedSize - (keptCopy?.fileSizeBytes ?? 0),
      );
      final refusal = await _reserveStorage(item.id, storageNeed);
      if (refusal != null) {
        throw _MustWaitException(refusal, need: storageNeed);
      }
      final downloadsDir = await _storagePath.getOfflineRoot();
      final subFolder = _buildSubFolder(fullItem);
      final fileName = _fileNameBeside(
        keptCopy?.localFilePath,
        _buildFileName(fullItem, quality),
      );
      late final Directory dir;
      if (PlatformDetection.isAndroid && _storagePath.isUsingMediaStore) {
        savePath = await MediaStoreService.getDownloadPath(
          fileName: fileName,
          relativePath: subFolder,
        );
        dir = File(savePath).parent;
      } else {
        dir = Directory('${downloadsDir.path}/$subFolder');
        if (!await dir.exists()) await dir.create(recursive: true);
        savePath = '${dir.path}/$fileName';
        final stale = File(savePath);
        if (await stale.exists()) await stale.delete();
      }
      if (preparationCancelled()) return;
      destinationOnRemovableStorage = await _storagePath.isOnRemovableStorage(
        savePath,
      );
      if (preparationCancelled()) return;
      if (_pluginEngineSupported) await _forgetEndedTasks(item.id);
      final metadata = await withMediaSegments(
        _client.itemsApi,
        item.id,
        fullItem.rawData,
      );
      if (preparationCancelled()) return;

      // A server with its own download registry (Silo) registers the
      // download and hands back the file to fetch, with its credentials.
      final serverDownloads = _serverDownloads;
      if (serverDownloads != null) {
        try {
          serverTicket = await serverDownloads.prepareDownload(
            _serverDownloadRequest(
              fullItem,
              quality,
              mediaSourceId: mediaSourceId,
            ),
            // A converted file is made on the server first, and its progress
            // shows like a server transcode's.
            onPreparing: (preparation) {
              _activeDownloads[item.id] = DownloadProgress(
                itemId: item.id,
                fileName: item.name,
                progress: preparation.progress ?? -1,
                etaSeconds: preparation.remainingSeconds,
                quality: quality,
              );
              notifyListeners();
            },
            isCancelled: () => cancelToken.isCancelled,
          );
        } on ServerDownloadCancelled {
          _forgetOnServer([item.id]);
          preparationCancelled();
          return;
        }
        if (preparationCancelled()) {
          _forgetOnServer([item.id]);
          return;
        }
        transferQuality = DownloadQuality.original;
      }

      if (keptCopy == null) {
        await _offlineRepo.upsertItem(
          DownloadedItemsCompanion(
            itemId: Value(item.id),
            serverId: Value(item.serverId),
            type: Value(item.type ?? 'Unknown'),
            name: Value(item.name),
            metadataJson: Value(jsonEncode(metadata)),
            downloadStatus: const Value(1),
            qualityPreset: Value(quality.name),
            downloadSource: Value(source.name),
            seriesId: Value(item.seriesId),
            seasonId: Value(item.seasonId),
            seriesName: Value(item.seriesName),
            seasonName: Value(fullItem.rawData['SeasonName'] as String?),
            indexNumber: Value(item.indexNumber),
            parentIndexNumber: Value(item.parentIndexNumber),
            playbackPositionTicks: Value(fullItem.playbackPositionTicks ?? 0),
          ),
        );
      }
      _preparing.remove(item.id);
      _transferring.add(_queueKey(item.id));
      // A finished copy keeps its row until the new file is in, so the new
      // one's details wait in the queue.
      _updateSavedQueue(
        item.id,
        QueuedDownloadStatus.started,
        metadataJson: keptCopy == null ? null : jsonEncode(metadata),
      );
      await _queueWrites;

      _downloadStartTimes[item.id] = DateTime.now();

      if (!_hasAuthToken()) {
        throw StateError(
          'Missing authentication token for download request. Please re-login and try again.',
        );
      }

      final initialProgress = _initialProgressForQuality(transferQuality);
      useTransmuxEngine = downloadUsesTransmuxEngine(
        isAndroid: PlatformDetection.isAndroid,
        qualityTranscoded: transferQuality.isTranscoded,
        itemSupportsTranscodedDownload: _supportsTranscodedDownload(
          fullItem.type,
        ),
        serverNeedsLegacyTls: _serverNeedsLegacyTls,
      );

      _activeDownloads[item.id] = DownloadProgress(
        itemId: item.id,
        fileName: fileName,
        progress: initialProgress,
        quality: quality,
      );
      if (!pluginOwnsNotifications()) {
        await _notificationService.showProgress(
          itemName: _notificationLabel(item),
          progress: initialProgress,
          batchTotal: _totalQueued,
          batchCompleted: _completedCount,
        );
      }
      notifyListeners();

      // Every transcoded download carries a session id so the server's job
      // can be recognized again, whether or not it is reported as activity.
      String? transcodePlaySessionId;
      if (serverTicket == null &&
          quality.isTranscoded &&
          _supportsTranscodedDownload(fullItem.type)) {
        transcodePlaySessionId = const Uuid().v4();
      }
      final reportActivity =
          transcodePlaySessionId != null &&
          _prefs.get(UserPreferences.reportDownloadsAsActivity);
      if (reportActivity) {
        activityPlaySessionId = transcodePlaySessionId;
        activityMediaSourceId = _primaryMediaSourceId(fullItem);
        activityResumeTicks = fullItem.playbackPositionTicks ?? 0;
      }

      final url =
          serverTicket?.url.toString() ??
          _buildDownloadUrl(
            item.id,
            fullItem,
            quality,
            playSessionId: transcodePlaySessionId,
            audioStreamIndex: audioStreamIndex,
          );
      if (transcodePlaySessionId != null) {
        _startTranscodeStatusPolling(item.id, transcodePlaySessionId);
      }
      final headers = serverTicket?.headers ?? _buildDownloadRequestHeaders();

      if (activityPlaySessionId != null) {
        _reportDownloadActivity(
          phase: _DownloadActivityPhase.start,
          itemId: item.id,
          mediaSourceId: activityMediaSourceId,
          playSessionId: activityPlaySessionId,
          positionTicks: activityResumeTicks,
        );
        final heartbeatSessionId = activityPlaySessionId;
        activityHeartbeat = Timer.periodic(const Duration(seconds: 10), (_) {
          _reportDownloadActivity(
            phase: _DownloadActivityPhase.progress,
            itemId: item.id,
            mediaSourceId: activityMediaSourceId,
            playSessionId: heartbeatSessionId,
            positionTicks: activityResumeTicks,
          );
        });
      }

      void onReceiveProgress(
        int received,
        int total, {
        int? bytesPerSecond,
        int? etaSeconds,
      }) {
        var rawProgress = _calculateProgress(
          received: received,
          total: total,
          estimatedSize: estimatedSize,
          quality: transferQuality,
        );
        // The byte count of a transcoded stream says nothing about how far
        // along it is, but the server's own transcode percentage does.
        if (rawProgress < 0) {
          rawProgress = _serverTranscodeProgress[item.id] ?? rawProgress;
        }
        final update = _transferProgress(
          itemId: item.id,
          fileName: fileName,
          quality: transferQuality,
          progress: rawProgress >= 1.0 ? 0.99 : rawProgress,
          received: received,
          total: total,
          reportedBytesPerSecond: bytesPerSecond,
          reportedEtaSeconds: etaSeconds,
        );
        if (update == null) return;
        final progress = update.progress;
        _activeDownloads[item.id] = update;
        if (_shouldPersistProgress(item.id, progress)) {
          unawaited(
            _offlineRepo.updateUnfinishedDownload(
              item.id,
              1,
              progress: _storedProgress(progress),
            ),
          );
        }
        if (!pluginOwnsNotifications() &&
            _shouldUpdateSystemNotification(item.id, progress)) {
          unawaited(
            _notificationService.showProgress(
              itemName: _notificationLabel(item),
              progress: progress,
              batchTotal: _totalQueued,
              batchCompleted: _completedCount,
            ),
          );
        }
        notifyListeners();
      }

      var usePluginEngine = _pluginEngineFor(
        transferQuality,
        destinationOnRemovableStorage: destinationOnRemovableStorage,
      );

      Future<Response> engineDownload(String downloadUrl) async {
        // Fallback URLs are direct copies with their own seek index, so only
        // the primary transcode URL goes through the transmux engine.
        if (useTransmuxEngine && downloadUrl == url) {
          try {
            return await _downloadWithTransmux(
              downloadUrl,
              itemId: item.id,
              savePath: savePath!,
              headers: headers,
              cancelToken: cancelToken,
              onReceiveProgress: onReceiveProgress,
            );
          } on TransmuxUnavailableException {
            // The native side refused this one (busy, missing, or an old
            // device). The regular engines still produce a playable file.
            useTransmuxEngine = false;
          }
        }
        if (usePluginEngine) {
          try {
            return await _downloadWithPlugin(
              downloadUrl,
              item: fullItem,
              quality: transferQuality,
              savePath: savePath!,
              headers: headers,
              cancelToken: cancelToken,
              onReceiveProgress: onReceiveProgress,
            );
          } on _TlsRejectedException {
            // The native engine can't accept this server's certificate,
            // typically self-signed. Remember that and fall back to the
            // legacy in-process engine, which can accept it when the user
            // allowed self-signed certificates, for this and all future
            // downloads from this server.
            usePluginEngine = false;
            await _markServerNeedsLegacyTls();
          } on _NeverStartedException {
            // Only for this attempt, since what blocks the task is the network
            // the device is on rather than the server.
            usePluginEngine = false;
          }
        }
        ServerLog.downloads('${item.id} using the in-process engine');
        return _legacyEngine.downloadWithHangGuard(
          downloadUrl,
          savePath!,
          options: Options(headers: headers, method: 'GET'),
          cancelToken: cancelToken,
          estimatedSize: estimatedSize,
          onReceiveProgress: onReceiveProgress,
          clientCertificate: _clientCertificate,
        );
      }

      Future<Response?> tryFallbackDownload() async {
        final fallbackUrls = _buildDownloadFallbackUrls(
          fullItem,
          primaryUrl: url,
        );

        for (final fallbackUrl in fallbackUrls) {
          try {
            final response = await engineDownload(fallbackUrl);
            return response;
          } on DioException {
            continue;
          } on TimeoutException {
            continue;
          }
        }

        return null;
      }

      Response? downloadResponse;
      try {
        downloadResponse = await engineDownload(url);
      } on DioException catch (e) {
        // The fallbacks are Jellyfin's own URLs. A server-prepared file has
        // no other address.
        if (serverTicket != null ||
            !_shouldRetryWithFallback(fullItem, quality, e) ||
            (e.response == null && await _serverIsGone())) {
          rethrow;
        }

        final fallbackResponse = await tryFallbackDownload();
        if (fallbackResponse == null) {
          rethrow;
        }
        downloadResponse = fallbackResponse;
      } on TimeoutException {
        if (serverTicket != null || await _serverIsGone()) rethrow;
        final fallbackResponse = await tryFallbackDownload();
        if (fallbackResponse == null) {
          rethrow;
        }
        downloadResponse = fallbackResponse;
      }

      final savedFile = File(savePath);

      final currentProgress = _activeDownloads[item.id];
      final bytesReceived = currentProgress?.bytesReceived ?? 0;

      _activeDownloads[item.id] = DownloadProgress(
        itemId: item.id,
        fileName: fileName,
        progress: 1.0,
        bytesReceived: bytesReceived,
        quality: quality,
      );
      await _offlineRepo.updateUnfinishedDownload(item.id, 1, progress: 1.0);
      notifyListeners();
      await _validateDownloadedFile(
        savedFile,
        quality,
        bytesReceived: bytesReceived,
        response: downloadResponse,
        runtime: fullItem.runtime,
      );

      if (fullItem.type == 'Book') {
        final corrected = await _correctBookExtension(
          savedFile,
          downloadResponse,
        );
        if (corrected != null) {
          savePath = corrected;
        }
      }

      await _completeDownload(item.id, savePath);
      if (serverTicket != null) {
        final ticket = serverTicket;
        unawaited(
          _serverDownloads?.downloadFinished(ticket).catchError((Object e) {
            debugPrint('[Download] Server not told ${item.id} finished: $e');
          }),
        );
      }

      _activeDownloads[item.id] = DownloadProgress(
        itemId: item.id,
        fileName: fileName,
        progress: 1.0,
        isComplete: true,
        quality: quality,
      );
      notifyListeners();

      unawaited(
        _runPostCompletionTasks(
          item: fullItem,
          savePath: savePath,
          dir: dir,
          fileName: fileName,
          serverTicket: serverTicket,
        ),
      );
    } on _MustWaitException {
      rethrow;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel && !_isGuardTimeoutCancel(e)) {
        _activeDownloads.remove(item.id);
        final imageDir = await _storagePath.getImageCacheDir();
        if (savePath != null) {
          await _deleteFileArtifacts(savePath);
        }
        if (await _offlineRepo.deleteUnfinishedItem(item.id)) {
          await _deleteItemImages(item.id, imageDir);
          await _cleanupEpisodeContainers(item, imageDir);
        }
        await _notificationService.dismiss();
        if (serverTicket != null) _forgetOnServer([item.id]);
      } else {
        await waitInstead(e);
        final friendlyError = _friendlyDioError(e);
        if (savePath != null) {
          await _deleteFileArtifacts(savePath);
        }
        _activeDownloads[item.id] = DownloadProgress(
          itemId: item.id,
          fileName: item.name,
          error: friendlyError,
          quality: quality,
        );
        await _offlineRepo.updateUnfinishedDownload(
          item.id,
          3,
          error: friendlyError,
        );
        if (!pluginReportsFailures()) {
          await _notifyDownloadError(item.name, friendlyError);
        }
        _emitError('${item.name}: $friendlyError');
      }
    } on TimeoutException catch (e) {
      await waitInstead(e);
      final friendlyError = _friendlyGenericError(e);
      if (savePath != null) {
        await _deleteFileArtifacts(savePath);
      }
      _activeDownloads[item.id] = DownloadProgress(
        itemId: item.id,
        fileName: item.name,
        error: friendlyError,
        quality: quality,
      );
      await _offlineRepo.updateUnfinishedDownload(
        item.id,
        3,
        error: friendlyError,
      );
      if (!pluginReportsFailures()) {
        await _notifyDownloadError(item.name, friendlyError);
      }
      _emitError('${item.name}: $friendlyError');
    } catch (e) {
      await waitInstead(e);
      final friendlyError = e is PathAccessException
          ? 'Cannot write to download folder. '
                'Please reset the download location in Settings → Downloads, '
                'or grant storage permissions.'
          : e.toString();
      if (savePath != null) {
        await _deleteFileArtifacts(savePath);
      }
      _activeDownloads[item.id] = DownloadProgress(
        itemId: item.id,
        fileName: item.name,
        error: friendlyError,
        quality: quality,
      );
      await _offlineRepo.updateUnfinishedDownload(
        item.id,
        3,
        error: friendlyError,
      );
      if (!pluginReportsFailures()) {
        await _notifyDownloadError(item.name, friendlyError);
      }
      _emitError('${item.name}: $friendlyError');
    } finally {
      activityHeartbeat?.cancel();
      if (activityPlaySessionId != null) {
        _reportDownloadActivity(
          phase: _DownloadActivityPhase.stop,
          itemId: item.id,
          mediaSourceId: activityMediaSourceId,
          playSessionId: activityPlaySessionId,
          positionTicks: activityResumeTicks,
        );
      }
      _downloadStartTimes.remove(item.id);
      _cancelTokens.remove(item.id);
      _lastPersistedProgress.remove(item.id);
      _lastNotifiedProgress.remove(item.id);
      _lastPublished.remove(item.id);
      _transferRates.remove(item.id);
      _transcodeStatusTimers.remove(item.id)?.cancel();
      _serverTranscodeProgress.remove(item.id);
      _transcodeEtaSeconds.remove(item.id);
      notifyListeners();
    }
  }

  /// Deletes the plugin's records of earlier attempts at [itemId], so recovery
  /// can't take one for the transfer about to start.
  Future<void> _forgetEndedTasks(String itemId) async {
    try {
      final database = bgd.FileDownloader().database;
      for (final record in await database.allRecords(
        group: BackgroundDownloadCoordinator.mediaGroup,
      )) {
        if (record.status.isFinalState &&
            _itemIdForTask(record.task) == itemId) {
          await database.deleteRecordWithId(record.taskId);
        }
      }
    } catch (_) {}
  }

  /// The copy of [item] already on the device, when its file is still there.
  Future<DownloadedItem?> _finishedCopy(AggregatedItem item) async {
    final row = await _offlineRepo.getItem(item.id);
    final path = row?.localFilePath;
    if (row == null || row.downloadStatus != 2 || path == null) return null;
    final sameServer =
        row.serverId == item.serverId ||
        isStoredServer(
          row.serverId,
          serverId: _serverId,
          baseUrl: _client.baseUrl,
        );
    return sameServer && await File(path).exists() ? row : null;
  }

  /// [fileName], numbered when the copy at [keptPath] goes by the same name.
  /// The extension doesn't count, as subtitle files are named without it.
  String _fileNameBeside(String? keptPath, String fileName) {
    final base = p.basenameWithoutExtension(fileName);
    if (keptPath == null || p.basenameWithoutExtension(keptPath) != base) {
      return fileName;
    }
    return '$base (2)${p.extension(fileName)}';
  }

  // Best effort reporting of a transcoded download as a server play session so
  // it shows up in the Jellyfin dashboard. This must never affect the download,
  // so every call is fire and forget and swallows its errors. The position is
  // held at the item's existing resume point across start, progress, and stop
  // so a download never moves the user's watch progress.
  void _reportDownloadActivity({
    required _DownloadActivityPhase phase,
    required String itemId,
    required String? mediaSourceId,
    required String playSessionId,
    required int positionTicks,
  }) {
    unawaited(() async {
      try {
        final api = _client.playbackApi;
        switch (phase) {
          case _DownloadActivityPhase.start:
            await api.reportPlaybackStart(
              PlaybackStartReport(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                playSessionId: playSessionId,
                playMethod: PlayMethod.transcode,
                positionTicks: positionTicks,
              ).toJson(),
            );
          case _DownloadActivityPhase.progress:
            await api.reportPlaybackProgress(
              PlaybackProgressReport(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                playSessionId: playSessionId,
                positionTicks: positionTicks,
              ).toJson(),
            );
          case _DownloadActivityPhase.stop:
            await api.reportPlaybackStopped(
              PlaybackStopReport(
                itemId: itemId,
                mediaSourceId: mediaSourceId,
                playSessionId: playSessionId,
                positionTicks: positionTicks,
              ).toJson(),
            );
        }
      } catch (_) {}
    }());
  }

  /// Queues every item in [items] that is not already downloaded or in
  /// flight. Resolves once the whole batch has finished, succeeded or not.
  /// [ownerId] is the series, season or collection the batch was started
  /// from, for [batchProgressFor].
  Future<void> downloadItems(
    List<AggregatedItem> items, {
    DownloadQuality quality = DownloadQuality.original,
    DownloadSource source = DownloadSource.manual,
    String? ownerId,
  }) async {
    final batch = await queueDownloads(
      items,
      quality: quality,
      source: source,
      ownerId: ownerId,
    );
    await batch.done;
  }

  /// Like [downloadItems] but returns as soon as the batch is queued, so a
  /// caller that must not wait hours for the transfers (the auto-download
  /// check) still learns what was queued.
  @override
  Future<DownloadBatch> queueDownloads(
    List<AggregatedItem> items, {
    DownloadQuality quality = DownloadQuality.original,
    DownloadSource source = DownloadSource.manual,
    String? ownerId,
  }) async {
    // "Cancel all" is a user decision; only the user's next batch may lift
    // it while the cancelled transfers are still winding down.
    if (_cancelAllRequested) {
      if (source == DownloadSource.manual || _canClearCancelAllGate()) {
        _cancelAllRequested = false;
      } else {
        return DownloadBatch(queued: const [], done: Future.value());
      }
    }
    final toQueue = await _withoutDownloadedOrInFlight(
      items,
      skipCompleted: source != DownloadSource.manual,
    );
    if (toQueue.isEmpty) {
      return DownloadBatch(queued: const [], done: Future.value());
    }

    final generation = _batchGeneration;
    // Single downloads count themselves too, so a batch opening on top of
    // their leftovers would reach its total early and call itself finished
    // while transfers are still running.
    if (_openBatches == 0) {
      _resetBatch();
    }
    _openBatches++;
    _totalQueued += toQueue.length;
    final queuedIds = {for (final item in toQueue) item.id};
    if (ownerId != null) {
      // A restored batch leaves its items behind once it is done.
      if (batchProgressFor(ownerId) == null) _batchItemsByOwner.remove(ownerId);
      _batchItemsByOwner.putIfAbsent(ownerId, () => {}).addAll(queuedIds);
    }
    notifyListeners();

    final downloads = <Future<void>>[];
    for (final item in toQueue) {
      // One failing item must not reject the whole batch; its failure is
      // already recorded as an error entry on the service.
      downloads.add(
        downloadItem(
          item,
          quality: quality,
          source: source,
          ownerId: ownerId,
        ).catchError((_) {}),
      );
    }
    final done = Future.wait(downloads).then((_) {}).whenComplete(() async {
      // A cancelled batch's counters were already cleared by cancelAll.
      if (generation != _batchGeneration) return;
      final ids = _batchItemsByOwner[ownerId];
      if (ids != null && (ids..removeAll(queuedIds)).isEmpty) {
        _batchItemsByOwner.remove(ownerId);
      }
      _openBatches--;
      if (_openBatches == 0) {
        _resetBatch();
        await _notificationService.dismiss();
      }
      notifyListeners();
    });
    return DownloadBatch(queued: toQueue, done: done);
  }

  /// [skipCompleted] keeps the auto-downloader from re-queueing what it
  /// already holds. Manual batches leave it off, where a downloaded item is
  /// the user asking for another quality and dropping it would leave the
  /// button doing nothing.
  Future<List<AggregatedItem>> _withoutDownloadedOrInFlight(
    List<AggregatedItem> items, {
    required bool skipCompleted,
  }) async {
    final completed = skipCompleted
        ? {
            for (final ref in await _offlineRepo.getDownloadRefs())
              if (ref.downloadStatus == 2) ref.itemId,
          }
        : const <String>{};
    final inFlight = inFlightItemIds;
    final seen = <String>{};
    return [
      for (final item in items)
        if (seen.add(item.id) &&
            !completed.contains(item.id) &&
            !inFlight.contains(item.id))
          item,
    ];
  }

  /// Fields requested for batch fetches so the download sheet can estimate
  /// sizes and filter on watched state before anything is queued.
  static const _batchFetchFields =
      'MediaStreams,MediaSources,RunTimeTicks,UserData,DateCreated';

  /// The episodes of [seriesId], or of one of its seasons when [seasonId] is
  /// given, with runtime, media sources and user data populated so sizes and
  /// watched state are known before anything is queued.
  @override
  Future<List<AggregatedItem>> fetchEpisodes(
    String seriesId, {
    String? seasonId,
  }) async {
    final data = await _client.itemsApi.getEpisodes(
      seriesId,
      seasonId: seasonId,
      fields: _batchFetchFields,
    );
    return _toItems(data['Items'] as List?);
  }

  @override
  String get serverBaseUrl => _client.baseUrl;

  @override
  Future<List<AggregatedItem>> fetchRecentlyPlayedEpisodes({
    DateTime? playedAfter,
  }) => readRecentlyPlayedEpisodes((startIndex) async {
    final raw = await fetchRecentlyPlayedEpisodeItems(
      _client,
      startIndex: startIndex,
    );
    return (read: raw.length, items: _toItems(raw));
  }, playedAfter: playedAfter);

  List<AggregatedItem> _toItems(List? rawItems) {
    if (rawItems == null) return const [];
    final serverId = _client.baseUrl;
    return [
      for (final raw in rawItems.whereType<Map>())
        if (raw['Id']?.toString() case final id? when id.isNotEmpty)
          AggregatedItem(
            id: id,
            serverId: serverId,
            rawData: raw.cast<String, dynamic>(),
          ),
    ];
  }

  Future<void> downloadAlbum(
    String albumId, {
    DownloadQuality quality = DownloadQuality.original,
  }) async {
    final data = await _client.itemsApi.getItems(
      parentId: albumId,
      includeItemTypes: const ['Audio'],
      sortBy: 'ParentIndexNumber,IndexNumber,SortName',
      fields: 'MediaStreams,MediaSources,RunTimeTicks',
    );
    final rawItems = (data['Items'] as List?) ?? const [];
    final tracks = rawItems
        .whereType<Map>()
        .map((raw) => raw.cast<String, dynamic>())
        .where((raw) => (raw['Id']?.toString() ?? '').isNotEmpty)
        .map(
          (raw) => AggregatedItem(
            id: raw['Id']!.toString(),
            serverId: _client.baseUrl,
            rawData: raw,
          ),
        )
        .toList();
    await downloadItems(tracks, quality: quality);
  }

  /// Every playable leaf item inside the collection [boxSetId], with runtime,
  /// media sources and user data populated.
  Future<List<AggregatedItem>> fetchBoxSetPlayableItems(String boxSetId) async {
    final data = await _client.itemsApi.getItems(
      parentId: boxSetId,
      recursive: true,
      includeItemTypes: const ['Episode', 'Movie', 'Video', 'Audio'],
      fields: _batchFetchFields,
    );
    return _toItems(data['Items'] as List?);
  }

  Future<bool> deleteDownloadedItems(List<AggregatedItem> items) async {
    var allSucceeded = true;
    final seenIds = <String>{};

    for (final item in items) {
      if (!seenIds.add(item.id)) {
        continue;
      }

      final succeeded = await deleteDownloadedFiles(item);
      if (!succeeded) {
        allSucceeded = false;
      }
    }

    return allSucceeded;
  }

  @override
  Future<bool> deleteDownloadedFiles(AggregatedItem item) async {
    // Read before the rows go: a season or series takes its episodes along.
    final removedIds = await _relatedImageIds(item);
    final deleted = await _deleteDownloadedFiles(item);
    if (deleted) {
      for (final id in removedIds) {
        await _prefs.forgetDownloadKept(_serverId, id);
      }
    }
    return deleted;
  }

  /// Falls back to the base url without a factory, like serverIdOf does for
  /// a client it doesn't know.
  String get _serverId =>
      GetIt.instance.isRegistered<MediaServerClientFactory>()
      ? GetIt.instance<MediaServerClientFactory>().serverIdOf(_client)
      : _client.baseUrl;

  /// [deleteDownloadedFiles] for a download of [serverId], refused when this
  /// service talks to another server: a pass planned before a server switch
  /// must not act on the new server's rows. An item being downloaded again is
  /// left alone too.
  Future<bool> deleteServerDownload(
    AggregatedItem item, {
    required String serverId,
  }) async {
    if (_serverId != serverId || inFlightItemIds.contains(item.id)) {
      return false;
    }
    return deleteDownloadedFiles(item);
  }

  /// Cancels whatever [item] covers that is queued or transferring, and takes
  /// it off the queue. Waits for running transfers to clean up, so none of
  /// them writes a file back afterwards.
  Future<void> _stopDownloadsOf(AggregatedItem item) async {
    await _queueWrites;
    final queued = await _offlineRepo.getQueuedDownloads(
      serverId: _serverId,
      userId: _userId,
    );
    final ids = {
      item.id,
      ...await _downloadedItemIdsUnder(item),
      for (final entry in queued.map(_QueuedDownload.fromRow))
        if (switch (item.type) {
          'Series' => entry.item.seriesId == item.id,
          'Season' => entry.item.seasonId == item.id,
          _ => false,
        })
          entry.item.id,
    };
    // One still being prepared has written nothing, and stops by itself.
    final running = [
      for (final id in ids)
        if (!_preparing.contains(id)) ?_transfers[id],
    ];
    _cancelInFlight(ids);
    if (_pluginEngineSupported) await _cancelUnattendedTasks(ids);
    await Future.wait(running)
        .timeout(const Duration(seconds: 10))
        .then((_) {}, onError: (_) {});
    _activeDownloads.removeWhere(
      (id, progress) => ids.contains(id) && !progress.isInFlight,
    );
    await _queueWrites;
    await _offlineRepo.deleteQueuedDownloads(ids);
  }

  /// Cancels the native transfers of [itemIds] this instance isn't following.
  Future<void> _cancelUnattendedTasks(Set<String> itemIds) async {
    try {
      final downloader = bgd.FileDownloader();
      final records = await downloader.database.allRecords(
        group: BackgroundDownloadCoordinator.mediaGroup,
      );
      for (final task in records.map((record) => record.task)) {
        final itemId = _itemIdForTask(task);
        if (!itemIds.contains(itemId) || _pluginContexts.containsKey(itemId)) {
          continue;
        }
        await downloader.cancelTaskWithId(task.taskId);
        await downloader.database.deleteRecordWithId(task.taskId);
      }
    } catch (_) {}
  }

  Future<bool> _deleteDownloadedFiles(AggregatedItem item) async {
    try {
      await _stopDownloadsOf(item);
      final downloadsDir = await _storagePath.getOfflineRoot();
      final subFolder = _buildSubFolder(item);
      final targetDir = Directory('${downloadsDir.path}/$subFolder');
      final imageDir = await _storagePath.getImageCacheDir();
      final ownRow = await _ownRow(item.id);
      if (item.type != 'Season' && item.type != 'Series') {
        await _deleteStoredFile(ownRow);
      }
      if (_serverDownloads != null) {
        _forgetOnServer(await _downloadedItemIdsUnder(item));
      }

      switch (item.type) {
        case 'Movie':
          if (await targetDir.exists() &&
              !await _holdsOtherDownloads(targetDir, item.id)) {
            await targetDir.delete(recursive: true);
          }
          // Older builds added the year to these names a second time.
          if (_nameEndsWithYear(item)) {
            final doubledYearDir = Directory(
              '${targetDir.path} (${item.productionYear})',
            );
            if (await doubledYearDir.exists() &&
                !await _holdsOtherDownloads(doubledYearDir, item.id)) {
              await doubledYearDir.delete(recursive: true);
            }
          }
          await _deleteItemImages(item.id, imageDir);
          await _offlineRepo.deleteItem(item.id);
          return true;

        case 'Episode':
          await _deleteCandidateFileArtifacts(targetDir, item, downloadsDir);
          await _deleteItemImages(item.id, imageDir);
          await _offlineRepo.deleteItem(item.id);
          await _cleanupEpisodeContainers(item, imageDir);
          return true;

        case 'Audio':
        case 'AudioBook':
        case 'Book':
          await _deleteCandidateFileArtifacts(targetDir, item, downloadsDir);
          await _deleteItemImages(item.id, imageDir);
          await _offlineRepo.deleteItem(item.id);
          return true;

        case 'Season':
          final seasonImageIds = await _relatedImageIds(item);
          if (await targetDir.exists()) {
            await targetDir.delete(recursive: true);
            final seriesDir = targetDir.parent;
            if (await seriesDir.exists()) {
              final remaining = await seriesDir.list().length;
              if (remaining == 0) await seriesDir.delete();
            }
          }
          await _deleteImagesForIds(seasonImageIds, imageDir);
          await _offlineRepo.deleteSeasonItems(item.id);
          return true;

        case 'Series':
          final seriesImageIds = await _relatedImageIds(item);
          final seriesName = _sanitizePath(item.seriesName ?? item.name);
          final seriesDir = Directory('${downloadsDir.path}/TV/$seriesName');
          if (await seriesDir.exists()) await seriesDir.delete(recursive: true);
          await _deleteImagesForIds(seriesImageIds, imageDir);
          await _offlineRepo.deleteSeriesItems(item.id);
          return true;

        default:
          final defaultDir = Directory(
            '${downloadsDir.path}/Other/${_sanitizePath(item.name)}',
          );
          if (await defaultDir.exists())
            await defaultDir.delete(recursive: true);
          await _deleteItemImages(item.id, imageDir);
          await _offlineRepo.deleteItem(item.id);
          return true;
      }
    } catch (_) {
      return false;
    } finally {
      // Download buttons only re-check their offline state on a notify.
      notifyListeners();
    }
  }

  /// This server's row for [itemId]. Emby ids are plain numbers, so another
  /// server's download can share one.
  Future<DownloadedItem?> _ownRow(String itemId) async {
    for (final row in await _offlineRepo.getItemsWithId(itemId)) {
      if (isStoredServer(
        row.serverId,
        serverId: _serverId,
        baseUrl: _client.baseUrl,
      )) {
        return row;
      }
    }
    return null;
  }

  /// Deletes the file the row says it downloaded, with its subtitles and the
  /// folders it leaves empty. The other paths are built from the item's
  /// current metadata, which a refresh may have renamed since (a "TBA"
  /// episode title, a corrected year). A failure fails the delete, so the
  /// row stays and a later delete can retry the file.
  Future<void> _deleteStoredFile(DownloadedItem? row) async {
    final path = row?.localFilePath;
    if (path == null || path.isEmpty) return;
    await _deleteFileArtifacts(path);
  }

  /// Whether another download's file sits under [dir], which a movie's
  /// folder can share: the same title and year from a second server or a
  /// second library.
  Future<bool> _holdsOtherDownloads(Directory dir, String itemId) async {
    final prefix = '${dir.path}/';
    for (final row in await _offlineRepo.getItems()) {
      final path = row.localFilePath;
      if (row.itemId != itemId && path != null && path.startsWith(prefix)) {
        return true;
      }
    }
    return false;
  }

  /// The movies and episodes deleting [item] removes: itself, or a season's
  /// or series' downloaded episodes.
  Future<List<String>> _downloadedItemIdsUnder(AggregatedItem item) async {
    final rows = switch (item.type) {
      'Season' => await _offlineRepo.getSeasonEpisodes(item.id),
      'Series' => await _offlineRepo.getSeriesEpisodes(item.id),
      _ => null,
    };
    return rows == null ? [item.id] : [for (final row in rows) row.itemId];
  }

  Future<void> _deleteItemImages(String itemId, Directory imageDir) async {
    final dir = Directory('${imageDir.path}/$itemId');
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  Future<bool> hasDownloadedFiles(AggregatedItem item) async {
    return _offlineRepo.isAvailableOffline(item.id);
  }

  Future<void> _downloadLyrics(AggregatedItem item) async {
    try {
      final data = await _client.itemsApi.getLyrics(item.id);
      final lyrics = data['Lyrics'] as List?;
      if (lyrics == null || lyrics.isEmpty) return;
      final imageDir = await _storagePath.getImageCacheDir();
      final itemDir = Directory('${imageDir.path}/${item.id}');
      if (!await itemDir.exists()) await itemDir.create(recursive: true);
      await File('${itemDir.path}/lyrics.json').writeAsString(jsonEncode(data));
    } catch (_) {}
  }

  Future<void> _downloadImages(AggregatedItem item) async {
    try {
      final imageDir = await _storagePath.getImageCacheDir();
      final itemDir = Directory('${imageDir.path}/${item.id}');
      if (!await itemDir.exists()) await itemDir.create(recursive: true);

      final authOptions = Options(headers: _buildAuthHeaders());
      String? posterPath, backdropPath, logoPath, thumbPath;

      // Fall back to album, series, or parent art so tracks and episodes
      // still get a poster offline.
      String? posterItemId, posterTag;
      if (item.primaryImageTag != null) {
        posterItemId = item.id;
        posterTag = item.primaryImageTag;
      } else if (item.albumId != null && item.albumPrimaryImageTag != null) {
        posterItemId = item.albumId;
        posterTag = item.albumPrimaryImageTag;
      } else if (item.seriesId != null && item.seriesPrimaryImageTag != null) {
        posterItemId = item.seriesId;
        posterTag = item.seriesPrimaryImageTag;
      } else if (item.parentPrimaryImageItemId != null &&
          item.parentPrimaryImageTag != null) {
        posterItemId = item.parentPrimaryImageItemId;
        posterTag = item.parentPrimaryImageTag;
      }
      if (posterItemId != null) {
        final url = _client.imageApi.getPrimaryImageUrl(
          posterItemId,
          maxHeight: 500,
          tag: posterTag,
        );
        posterPath = '${itemDir.path}/poster.jpg';
        try {
          await _downloadDio.download(url, posterPath, options: authOptions);
        } catch (_) {
          posterPath = null;
        }
      }

      if (item.backdropImageTags.isNotEmpty) {
        final url = _client.imageApi.getBackdropImageUrl(
          item.id,
          maxWidth: 1920,
          tag: item.backdropImageTags.first,
        );
        backdropPath = '${itemDir.path}/backdrop.jpg';
        try {
          await _downloadDio.download(url, backdropPath, options: authOptions);
        } catch (_) {
          backdropPath = null;
        }
      } else if (item.parentBackdropItemId != null &&
          item.parentBackdropImageTags.isNotEmpty) {
        final url = _client.imageApi.getBackdropImageUrl(
          item.parentBackdropItemId!,
          maxWidth: 1920,
          tag: item.parentBackdropImageTags.first,
        );
        backdropPath = '${itemDir.path}/backdrop.jpg';
        try {
          await _downloadDio.download(url, backdropPath, options: authOptions);
        } catch (_) {
          backdropPath = null;
        }
      }

      String? logoItemId, logoTag;
      if (item.logoImageTag != null) {
        logoItemId = item.id;
        logoTag = item.logoImageTag;
      } else if (item.seriesLogoImageTag != null) {
        final parentLogoItemId = item.rawData['ParentLogoItemId']?.toString();
        if (parentLogoItemId != null) {
          logoItemId = parentLogoItemId;
          logoTag = item.seriesLogoImageTag;
        }
      }
      if (logoItemId != null) {
        final url = _client.imageApi.getLogoImageUrl(
          logoItemId,
          maxWidth: 500,
          tag: logoTag,
        );
        logoPath = '${itemDir.path}/logo.png';
        try {
          await _downloadDio.download(url, logoPath, options: authOptions);
        } catch (_) {
          logoPath = null;
        }
      }

      String? thumbItemId, thumbTag;
      if (item.thumbImageTag != null) {
        thumbItemId = item.id;
        thumbTag = item.thumbImageTag;
      } else if (item.parentThumbItemId != null &&
          item.parentThumbImageTag != null) {
        thumbItemId = item.parentThumbItemId;
        thumbTag = item.parentThumbImageTag;
      }
      if (thumbItemId != null) {
        final url = _client.imageApi.getThumbImageUrl(
          thumbItemId,
          maxWidth: 1280,
          tag: thumbTag,
        );
        thumbPath = '${itemDir.path}/thumb.jpg';
        try {
          await _downloadDio.download(url, thumbPath, options: authOptions);
        } catch (_) {
          thumbPath = null;
        }
      }

      await _offlineRepo.setImagePaths(
        item.id,
        poster: posterPath,
        backdrop: backdropPath,
        logo: logoPath,
        thumb: thumbPath,
      );
    } catch (_) {}
  }

  /// The artwork the server keeps for a download (Silo: the manifest's
  /// artwork links), fetched with the ticket's credentials into the same
  /// files [_downloadImages] writes. It doesn't go through the client's image
  /// URLs, which on Silo only exist for items this session has read.
  ///
  /// A movie's poster is its poster. An episode's is its still, which is
  /// what Moonfin shows as an episode's primary image. The backdrop is the
  /// item's, or for an episode its series'. Returns the links for
  /// [_saveServerSeriesPoster].
  Future<Map<ServerDownloadArtworkKind, Uri>> _downloadServerArtwork(
    AggregatedItem item,
    ServerDownloadTicket ticket,
  ) async {
    final server = _serverDownloads;
    if (server == null) return const {};
    final artwork = await server.downloadArtwork(ticket);
    final imageDir = await _storagePath.getImageCacheDir();
    final itemDir = '${imageDir.path}/${item.id}';
    await _offlineRepo.setImagePaths(
      item.id,
      poster: await _fetchServerArtwork(
        artwork[ServerDownloadArtworkKind.poster],
        '$itemDir/poster.jpg',
        ticket,
      ),
      backdrop: await _fetchServerArtwork(
        artwork[ServerDownloadArtworkKind.backdrop],
        '$itemDir/backdrop.jpg',
        ticket,
      ),
      logo: await _fetchServerArtwork(
        artwork[ServerDownloadArtworkKind.logo],
        '$itemDir/logo.png',
        ticket,
      ),
    );
    return artwork;
  }

  /// An episode's series poster from its download, for the series' row when
  /// that has none (its own artwork comes through the client's image URLs,
  /// which can fail for a series this session never read). Kept in its own
  /// file, so it never meets the series' own download of `poster.jpg`.
  Future<void> _saveServerSeriesPoster(
    AggregatedItem item,
    ServerDownloadTicket ticket,
    Map<ServerDownloadArtworkKind, Uri> artwork,
  ) async {
    final seriesId = item.type == 'Episode' ? item.seriesId : null;
    final url = artwork[ServerDownloadArtworkKind.seriesPoster];
    if (seriesId == null || url == null) return;
    final series = await _offlineRepo.getItem(seriesId);
    if (series == null || (series.posterPath?.isNotEmpty ?? false)) return;
    final imageDir = await _storagePath.getImageCacheDir();
    final saved = await _fetchServerArtwork(
      url,
      '${imageDir.path}/$seriesId/series_poster.jpg',
      ticket,
    );
    if (saved != null) {
      await _offlineRepo.setImagePaths(seriesId, poster: saved);
    }
  }

  Future<String?> _fetchServerArtwork(
    Uri? url,
    String path,
    ServerDownloadTicket ticket,
  ) async {
    if (url == null) return null;
    try {
      await File(path).parent.create(recursive: true);
      await _downloadDio.download(
        url.toString(),
        path,
        options: Options(headers: ticket.headers),
      );
      return path;
    } catch (_) {
      return null;
    }
  }

  Future<void> _ensureParentContainers(AggregatedItem episode) async {
    if (episode.type == 'Audio' || episode.type == 'AudioBook') {
      await _ensureAlbumContainer(episode);
      return;
    }
    if (episode.type != 'Episode') return;

    if (episode.seriesId != null) {
      final existing = await _offlineRepo.getItem(episode.seriesId!);
      if (existing == null) {
        try {
          final seriesData = await _client.itemsApi.getItem(episode.seriesId!);
          final seriesItem = AggregatedItem(
            id: episode.seriesId!,
            serverId: episode.serverId,
            rawData: seriesData,
          );
          await _offlineRepo.upsertItem(
            DownloadedItemsCompanion(
              itemId: Value(episode.seriesId!),
              serverId: Value(episode.serverId),
              type: const Value('Series'),
              name: Value(seriesItem.name),
              metadataJson: Value(jsonEncode(seriesData)),
              downloadStatus: const Value(2),
              seriesName: Value(seriesItem.name),
            ),
          );
          _downloadImages(seriesItem);
        } catch (_) {}
      }
    }

    if (episode.seasonId != null) {
      final existing = await _offlineRepo.getItem(episode.seasonId!);
      if (existing == null) {
        try {
          final seasonData = await _client.itemsApi.getItem(episode.seasonId!);
          final seasonItem = AggregatedItem(
            id: episode.seasonId!,
            serverId: episode.serverId,
            rawData: seasonData,
          );
          await _offlineRepo.upsertItem(
            DownloadedItemsCompanion(
              itemId: Value(episode.seasonId!),
              serverId: Value(episode.serverId),
              type: const Value('Season'),
              name: Value(seasonItem.name),
              metadataJson: Value(jsonEncode(seasonData)),
              downloadStatus: const Value(2),
              seriesId: Value(episode.seriesId),
              seriesName: Value(episode.seriesName),
              seasonName: Value(seasonItem.name),
            ),
          );
          _downloadImages(seasonItem);
        } catch (_) {}
      }
    }
  }

  /// Creates a lightweight MusicAlbum container row (with images) so album
  /// groupings render offline, mirroring the Series/Season containers.
  Future<void> _ensureAlbumContainer(AggregatedItem track) async {
    final albumId = track.albumId;
    if (albumId == null || albumId.isEmpty) return;
    final existing = await _offlineRepo.getItem(albumId);
    if (existing != null) return;
    try {
      final albumData = await _client.itemsApi.getItem(albumId);
      final albumItem = AggregatedItem(
        id: albumId,
        serverId: track.serverId,
        rawData: albumData,
      );
      await _offlineRepo.upsertItem(
        DownloadedItemsCompanion(
          itemId: Value(albumId),
          serverId: Value(track.serverId),
          type: Value(albumItem.type ?? 'MusicAlbum'),
          name: Value(albumItem.name),
          metadataJson: Value(jsonEncode(albumData)),
          downloadStatus: const Value(2),
        ),
      );
      _downloadImages(albumItem);
    } catch (_) {}
  }

  Future<void> _downloadExternalSubtitles(
    AggregatedItem item,
    Directory dir,
    String fileNameBase,
  ) async {
    final mediaSourceId = _primaryMediaSourceId(item);
    final rawMediaSources = (item.rawData['MediaSources'] as List?) ?? const [];
    final streams = item.mediaStreams.isNotEmpty
        ? item.mediaStreams
        : (rawMediaSources.isNotEmpty &&
                  rawMediaSources.first is Map &&
                  (rawMediaSources.first as Map)['MediaStreams'] is List
              ? ((rawMediaSources.first as Map)['MediaStreams'] as List)
                    .whereType<Map>()
                    .map((m) => m.cast<String, dynamic>())
                    .toList()
              : const <Map<String, dynamic>>[]);
    if (streams.isEmpty) return;

    final authOptions = Options(headers: _buildAuthHeaders());
    for (final stream in streams) {
      if (stream['Type'] != 'Subtitle') continue;
      // External files download as-is. Embedded text and PGS subs the server
      // can extract also get saved as sidecars, which is the only subtitle
      // path a transcoded download has since the transcoded file carries none.
      final isExternal = stream['IsExternal'] == true;
      final supportsExternal = stream['SupportsExternalStream'] == true;
      final ext = canonicalSubtitleCodec(stream['Codec'] as String?);
      final isPgs = ext == 'pgssub';
      // Emby flags embedded PGS as not extractable but serves it as .sup, and
      // answers .pgssub with an empty file. Jellyfin only takes .pgssub.
      if (!isExternal && !supportsExternal && !isPgs) continue;
      final index = stream['Index'] as int? ?? 0;
      final format = isPgs && _client.serverType == ServerType.emby
          ? 'sup'
          : ext;
      // DeliveryUrl is computed by the server during PlaybackInfo and is often
      // absent from the plain item metadata. Fall back to the stable subtitle
      // stream endpoint so offline downloads match the streaming path.
      var deliveryUrl = stream['DeliveryUrl'] as String?;
      if (deliveryUrl == null || deliveryUrl.isEmpty) {
        deliveryUrl =
            '/Videos/${item.id}/$mediaSourceId/Subtitles/$index/0/Stream.$format';
      }
      final subUrl = deliveryUrl.startsWith('http')
          ? deliveryUrl
          : '${_client.baseUrl}$deliveryUrl';
      final subPath = '${dir.path}/${fileNameBase}_sub_$index.$ext';
      if (await File(subPath).exists()) continue;
      try {
        await _downloadDio.download(subUrl, subPath, options: authOptions);
      } catch (_) {}
    }
  }

  /// The subtitle files the server keeps for a download (Silo: the
  /// manifest's sidecars), fetched with the ticket's credentials and named
  /// as [_downloadExternalSubtitles] names them, by the stream they are, so
  /// the offline player finds them the same way.
  Future<void> _downloadServerSubtitles(
    AggregatedItem item,
    ServerDownloadTicket ticket,
    Directory dir,
    String fileNameBase,
  ) async {
    final server = _serverDownloads;
    if (server == null) return;
    final sources = item.mediaSources;
    final mediaSource =
        sources
            .where((s) => s['Id']?.toString() == ticket.mediaSourceId)
            .firstOrNull ??
        sources.firstOrNull;
    if (mediaSource == null) return;
    final subtitles = await server.downloadSubtitles(
      ticket,
      mediaSource: mediaSource,
    );
    final options = Options(headers: ticket.headers);
    final addedStreams = <Map<String, dynamic>>[];
    for (final subtitle in subtitles) {
      final path =
          '${dir.path}/${fileNameBase}_sub_${subtitle.streamIndex}.${subtitle.format}';
      try {
        await _downloadDio.download(
          subtitle.url.toString(),
          path,
          options: options,
        );
        if (subtitle.stream case final stream?) addedStreams.add(stream);
      } catch (e) {
        debugPrint('[Download] Subtitle ${subtitle.url} not saved: $e');
      }
    }
    // The offline player only shows a subtitle file whose stream it knows.
    await _offlineRepo.addMediaStreams(item.id, addedStreams);
  }

  /// Fetches the subtitle files a finished download should have but doesn't,
  /// which repairs downloads whose subtitle step never ran. Each item is
  /// checked once per run so a server that can't serve one isn't asked on
  /// every play.
  Future<void> restoreMissingSubtitles(String itemId) async {
    final row = await _offlineRepo.getItem(itemId);
    final path = row?.localFilePath;
    if (row == null || row.downloadStatus != 2 || path == null) return;
    // The repair rebuilds Jellyfin's subtitle URLs. A server with its own
    // download registry (Silo) delivered its sidecars with the file.
    if (_serverDownloads != null) return;
    if (!_subtitleRepairsTried.add(itemId)) return;
    final file = File(path);
    if (!await file.exists()) return;
    await _downloadExternalSubtitles(
      AggregatedItem(
        id: itemId,
        serverId: row.serverId,
        rawData: _offlineRepo.rowToRawData(row),
      ),
      file.parent,
      _fileNameBaseFromPath(path),
    );
  }

  void cancelDownload(String itemId) {
    final pending = _pendingDownloadByItemId.remove(itemId);
    if (pending != null) {
      _pendingDownloads.remove(pending);
      _waitingForSpace.remove(itemId);
      _watchForSpace();
      final progress = _activeDownloads[itemId];
      if (progress != null && progress.isQueued) {
        _activeDownloads.remove(itemId);
      }
      if (!pending.completer.isCompleted) pending.completer.complete();
      _removeFromSavedQueue(itemId);
      notifyListeners();
      return;
    }
    _cancelTokens[itemId]?.cancel();
  }

  /// Cancels only the batch started from [ownerId], leaving other batches
  /// running. Queued items go first so none of them starts in the gap.
  void cancelBatch(String ownerId) {
    final ids = _batchItemsByOwner[ownerId];
    if (ids == null) return;
    _cancelInFlight(ids);
  }

  void _cancelInFlight(Iterable<String> itemIds) {
    final queued = <String>[];
    final running = <String>[];
    for (final id in itemIds) {
      final progress = _activeDownloads[id];
      if (progress == null || !progress.isInFlight) continue;
      (progress.isQueued ? queued : running).add(id);
    }
    // Cancelled items never complete, so drop them from the shared total or
    // a batch still running beside this one could never reach it.
    // Restored items were never in it.
    _totalQueued = max(0, _totalQueued - queued.length - running.length);
    for (final id in [...queued, ...running]) {
      cancelDownload(id);
    }
  }

  void _clearPending() {
    for (final pending in _pendingDownloads) {
      if (!pending.completer.isCompleted) pending.completer.complete();
      final progress = _activeDownloads[pending.item.id];
      if (progress != null && progress.isQueued) {
        _activeDownloads.remove(pending.item.id);
      }
    }
    _pendingDownloads.clear();
    _pendingDownloadByItemId.clear();
    _waitingForSpace.clear();
    _watchForSpace();
  }

  void cancelAll() {
    _cancelAllRequested = true;
    _clearPending();
    if (!_replaced) {
      _writeQueue(
        () => _offlineRepo.clearDownloadQueue(
          serverId: _serverId,
          userId: _userId,
        ),
      );
    }
    // Running items release their own reservation when they finish; the
    // cleared queue has none.
    _reservedStorage.clear();
    for (final token in _cancelTokens.values) {
      token.cancel();
    }
    _cancelTokens.clear();
    if (_pluginEngineSupported) {
      // Also cancels media-group tasks with no live context (adopted from a
      // previous run or pre-server-switch).
      unawaited(
        bgd.FileDownloader()
            .cancelAll(group: BackgroundDownloadCoordinator.mediaGroup)
            .then((_) {}, onError: (_) {}),
      );
    }
    _batchGeneration++;
    _openBatches = 0;
    _batchItemsByOwner.clear();
    _resetBatch();
    _notificationService.dismiss();
    notifyListeners();
  }

  Future<void> clearAllDownloads() async {
    cancelAll();

    final allItems = await _offlineRepo.getItems();
    for (final item in allItems) {
      final path = item.localFilePath;
      if (path == null || path.isEmpty) {
        continue;
      }

      try {
        final f = File(path);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }

    final offlineRoot = await _storagePath.getOfflineRoot();
    const managedFolders = [
      'Movies',
      'TV',
      'Music',
      'Music Videos',
      'Audiobooks',
      'Books',
      'Other',
      'images',
    ];

    for (final folder in managedFolders) {
      final dir = Directory('${offlineRoot.path}/$folder');
      try {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      } catch (_) {}
    }

    await _offlineRepo.deleteAllItems();
    _activeDownloads.clear();
    _cancelTokens.clear();
    _downloadStartTimes.clear();
    _resetBatch();
    await _notificationService.dismiss();
    notifyListeners();
  }

  static const _interruptedTranscode =
      'Interrupted. Transcoded downloads cannot be resumed.';

  /// Settles what the last run left behind. [restoreQueue] also brings back
  /// its unfinished downloads.
  Future<void> recoverIncompleteDownloads({bool restoreQueue = true}) async {
    // Reconcile with the native engine's task database first: tasks may have
    // finished while the app was dead, still be running natively, or have
    // been rescheduled by the plugin at startup.
    var pluginRecords = <String, bgd.TaskRecord>{};
    final refused = <String>{};
    if (_pluginEngineSupported) {
      try {
        await _coordinator!.ensureInitialized();
        final records = await bgd.FileDownloader().database.allRecords(
          group: BackgroundDownloadCoordinator.mediaGroup,
        );
        // An item can have a record per attempt, and the latest one counts.
        records.sort(
          (a, b) => a.task.creationTime.compareTo(b.task.creationTime),
        );
        pluginRecords = {
          for (final record in records)
            if (_itemIdForTask(record.task) != null)
              _itemIdForTask(record.task)!: record,
        };
        refused.addAll(await _refuseKilledTasksThatCannotFit(pluginRecords));
      } catch (_) {}
    }

    final allItems = await _offlineRepo.getItems();

    for (final item in allItems) {
      if (refused.contains(item.itemId)) continue;
      if (item.downloadStatus == 1) {
        final record = pluginRecords[item.itemId];
        if (record != null && await _recoverFromTaskRecord(item, record)) {
          continue;
        }
        if (item.localFilePath != null) {
          final file = File(item.localFilePath!);
          if (await file.exists()) await file.delete();
        }
        if (item.metadataJson.isNotEmpty) {
          final qualityName = item.qualityPreset;
          final quality = DownloadQuality.fromName(qualityName);
          final isStatic = !quality.isTranscoded;
          if (isStatic) {
            await _offlineRepo.updateDownloadStatus(item.itemId, 0);
          } else {
            await _offlineRepo.updateDownloadStatus(
              item.itemId,
              3,
              error: _interruptedTranscode,
            );
          }
        } else {
          await _offlineRepo.updateDownloadStatus(
            item.itemId,
            3,
            error: 'Interrupted',
          );
        }
      } else if (item.downloadStatus == 2) {
        if (item.localFilePath != null) {
          final file = File(item.localFilePath!);
          if (!await file.exists()) {
            await _offlineRepo.updateDownloadStatus(
              item.itemId,
              3,
              error: 'File missing from disk',
            );
          }
        }
        final record = pluginRecords[item.itemId];
        if (record == null) continue;
        final started = await _offlineRepo.getStartedDownload(item.itemId);
        if (started != null) {
          await _recoverFromTaskRecord(item, record, replacement: started);
        }
      }
    }

    // Killed transfers that still fit come back now; the plugin no longer
    // revives them on its own (see BackgroundDownloadCoordinator).
    if (_pluginEngineSupported) {
      unawaited(
        _coordinator!.rescheduleKilledTasks().then((failed) {
          for (final task in failed) {
            final ctx = _pluginContexts[_itemIdForTask(task)];
            if (ctx == null || ctx.completer.isCompleted) continue;
            ctx.completer.completeError(
              DioException(
                type: DioExceptionType.unknown,
                requestOptions: RequestOptions(path: task.url),
                message: currentAppLocalizations().downloadNotRestarted,
              ),
            );
          }
        }),
      );
    }
    if (restoreQueue) await _restoreQueue();
    unawaited(sweepStagingDir());
  }

  /// Deletes staging leftovers the engine will never finish: everything once
  /// nothing is downloading, otherwise only files old enough that no live
  /// task or plugin retry can still be writing them. The staging dir holds
  /// nothing but engine temp files, so nothing else is ever touched.
  Future<void> sweepStagingDir({Directory? dir}) async {
    if (!PlatformDetection.isDesktop && !PlatformDetection.isAndroid) return;
    try {
      final staging = dir ?? await _storagePath.getStagingDir();
      if (!await staging.exists()) return;
      var downloadsIdle =
          _activeDownloads.isEmpty && _pendingDownloads.isEmpty;
      if (downloadsIdle && _pluginEngineSupported) {
        try {
          final records = await bgd.FileDownloader().database.allRecords(
            group: BackgroundDownloadCoordinator.mediaGroup,
          );
          downloadsIdle = !records.any(
            (r) =>
                r.status == bgd.TaskStatus.enqueued ||
                r.status == bgd.TaskStatus.running ||
                r.status == bgd.TaskStatus.paused ||
                r.status == bgd.TaskStatus.waitingToRetry,
          );
        } catch (_) {
          downloadsIdle = false;
        }
      }
      final now = DateTime.now();
      await for (final entity in staging.list(followLinks: false)) {
        if (isSweepableStagingFile(
          entity,
          now: now,
          downloadsIdle: downloadsIdle,
        )) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// Resolves an in-progress drift row against its native task record.
  /// Returns true when the record fully determined the outcome, or false to
  /// fall through to the interrupted-download handling. [replacement] is the
  /// queue entry when the record is for a new copy of a finished download.
  Future<bool> _recoverFromTaskRecord(
    DownloadedItem row,
    bgd.TaskRecord record, {
    QueuedDownload? replacement,
  }) async {
    ServerLog.downloads(
      '${row.itemId} left ${record.status.name} by the last run',
    );
    switch (record.status) {
      case bgd.TaskStatus.complete:
        await _finalizeUnattendedDownload(row.itemId, record.task);
        return true;
      case bgd.TaskStatus.enqueued:
      case bgd.TaskStatus.running:
      case bgd.TaskStatus.paused:
      case bgd.TaskStatus.waitingToRetry:
        _adoptRunningTask(row, record, replacement);
        return true;
      case bgd.TaskStatus.failed:
      case bgd.TaskStatus.notFound:
        final savePath = _savePathForTask(record.task);
        if (savePath != null) {
          try {
            await _deleteFileArtifacts(savePath);
          } catch (_) {}
        }
        await _failUnattended(
          row.itemId,
          friendlyDownloadFailure(record.exception?.description),
        );
        await bgd.FileDownloader().database.deleteRecordWithId(
          record.task.taskId,
        );
        return true;
      case bgd.TaskStatus.canceled:
        await bgd.FileDownloader().database.deleteRecordWithId(
          record.task.taskId,
        );
        return false;
    }
  }

  /// Transfers the plugin would revive after a kill, refused now when the
  /// rest of the file cannot fit, so no "Downloading" ever shows for them.
  /// Returns the item ids refused. Those in the saved queue go back to wait,
  /// and the rest are marked failed.
  Future<Set<String>> _refuseKilledTasksThatCannotFit(
    Map<String, bgd.TaskRecord> records,
  ) async {
    final refused = <String>{};
    if (records.isEmpty) return refused;
    final native = await _coordinator!.nativeTasks();
    for (final entry in records.entries) {
      final record = entry.value;
      final killed =
          (record.status == bgd.TaskStatus.enqueued ||
              record.status == bgd.TaskStatus.running) &&
          !native.contains(record.task);
      if (!killed) continue;
      final remaining = remainingTransferBytes(
        expectedFileSize: record.expectedFileSize,
        progress: record.progress,
      );
      if (remaining == null) continue;
      final row = await _offlineRepo.getItem(entry.key);
      final savedBytes = row?.downloadStatus == 2 ? row!.fileSizeBytes : 0;
      final refusal = (await storageRoom()).shortageFor((
        bytes: remaining,
        growth: remaining - savedBytes,
      ));
      if (refusal == null) continue;
      await bgd.FileDownloader().database.deleteRecordWithId(
        record.task.taskId,
      );
      refused.add(entry.key);
      final queued = await _offlineRepo.getQueuedDownload(
        serverId: _serverId,
        userId: _userId,
        itemId: entry.key,
      );
      if (queued != null) {
        // Its place in the saved queue brings it back to wait for space.
        await _discardUnfinished(entry.key, _savePathForTask(record.task));
        continue;
      }
      final l10n = currentAppLocalizations();
      final message = refusal == DownloadWait.storageLimit
          ? l10n.downloadStorageLimitReached
          : l10n.downloadNotEnoughStorage(
              formatBytes(remaining),
              formatBytes(await _deviceFreeBytes() ?? 0),
            );
      await _failUnattended(entry.key, message);
      final label = record.task.displayName;
      _emitError('$label: $message');
      unawaited(_notifyDownloadError(label, message));
    }
    return refused;
  }

  /// Re-attaches in-memory state to a native task that is still alive
  /// (running, enqueued, or rescheduled by the plugin at startup), so its
  /// progress shows in the UI and its completion is finalized.
  void _adoptRunningTask(
    DownloadedItem row,
    bgd.TaskRecord record,
    QueuedDownload? replacement,
  ) {
    _sources[row.itemId] = DownloadSource.fromName(
      replacement?.downloadSource ?? row.downloadSource,
    );
    final itemId = row.itemId;
    if (_pluginContexts.containsKey(itemId)) return;
    final savePath = _savePathForTask(record.task);
    if (savePath == null) {
      // Without a save path the context can't validate or finalize, so
      // completion is handled by _handleUnattendedTaskUpdate instead.
      return;
    }
    final quality = DownloadQuality.fromName(
      replacement?.qualityPreset ?? row.qualityPreset,
    );
    final fileName = p.basename(savePath);

    final ctx = _MediaDownloadContext(
      itemId: itemId,
      displayName: downloadNotificationLabel(
        currentAppLocalizations(),
        name: row.name,
        seriesName: row.seriesName,
        season: row.parentIndexNumber,
        episode: row.indexNumber,
      ),
      quality: quality,
      savePath: savePath,
      onReceiveProgress: (received, total, {bytesPerSecond, etaSeconds}) {
        final rawProgress = _calculateProgress(
          received: received,
          total: total,
          estimatedSize: 0,
          quality: quality,
        );
        final update = _transferProgress(
          itemId: itemId,
          fileName: fileName,
          quality: quality,
          progress: rawProgress >= 1.0 ? 0.99 : rawProgress,
          received: received,
          total: total,
          reportedBytesPerSecond: bytesPerSecond,
          reportedEtaSeconds: etaSeconds,
        );
        if (update == null) return;
        final progress = update.progress;
        _activeDownloads[itemId] = update;
        if (_shouldPersistProgress(itemId, progress)) {
          unawaited(
            _offlineRepo.updateUnfinishedDownload(
              itemId,
              1,
              progress: _storedProgress(progress),
            ),
          );
        }
        notifyListeners();
      },
    );
    ctx.currentTaskId = record.task.taskId;
    _pluginContexts[itemId] = ctx;
    _runningDownloadCount++;

    final cancelToken = CancelToken();
    _cancelTokens[itemId] = cancelToken;
    cancelToken.whenCancel
        .then((_) => bgd.FileDownloader().cancelTaskWithId(ctx.currentTaskId))
        .ignore();

    _activeDownloads[itemId] = DownloadProgress(
      itemId: itemId,
      fileName: fileName,
      progress: record.progress > 0 && record.progress <= 1
          ? record.progress
          : _initialProgressForQuality(quality),
      quality: quality,
    );
    notifyListeners();

    final transfer = ctx.completer.future
        .then((_) async {
          _pluginContexts.remove(itemId);
          _cancelTokens.remove(itemId);
          try {
            await _persistCompletedFile(itemId, savePath, quality);
            _activeDownloads[itemId] = DownloadProgress(
              itemId: itemId,
              fileName: fileName,
              progress: 1.0,
              isComplete: true,
              quality: quality,
            );
          } catch (e) {
            try {
              await _deleteFileArtifacts(savePath);
            } catch (_) {}
            await _offlineRepo.updateUnfinishedDownload(
              itemId,
              3,
              error: e.toString(),
            );
            _activeDownloads[itemId] = DownloadProgress(
              itemId: itemId,
              fileName: fileName,
              error: e.toString(),
              quality: quality,
            );
          }
          _settleSavedQueue(itemId);
          notifyListeners();
        })
        .catchError((Object e) async {
          _pluginContexts.remove(itemId);
          _cancelTokens.remove(itemId);
          final cancelled =
              e is DioException && e.type == DioExceptionType.cancel;
          // iOS cancels a transfer when the app is force quit, and says so at
          // the next launch.
          final cutOff = cancelled && !cancelToken.isCancelled;
          try {
            await _deleteFileArtifacts(savePath);
          } catch (_) {}
          if (cutOff) {
            // The plugin may have restarted it before hearing that.
            await bgd.FileDownloader().cancelTaskWithId(ctx.currentTaskId);
          }
          if (cancelled && !(cutOff && quality.isTranscoded)) {
            _activeDownloads.remove(itemId);
            if (cutOff && await retryDownload(itemId)) return;
            await _offlineRepo.deleteUnfinishedItem(itemId);
          } else if (!cutOff && await _putAdoptedBack(itemId, savePath, e)) {
            return;
          } else {
            final message = cutOff
                ? _interruptedTranscode
                : e is DioException
                ? _friendlyDioError(e)
                : e.toString();
            await _offlineRepo.updateUnfinishedDownload(
              itemId,
              3,
              error: message,
            );
            _activeDownloads[itemId] = DownloadProgress(
              itemId: itemId,
              fileName: fileName,
              error: message,
              quality: quality,
            );
            if (!cutOff) {
              if (!BackgroundDownloadCoordinator.reportsFailures) {
                unawaited(_notifyDownloadError(row.name, message));
              }
              _emitError('${row.name}: $message');
            }
          }
          _settleSavedQueue(itemId);
          notifyListeners();
        })
        .whenComplete(() {
          _runningDownloadCount--;
          unawaited(_startWhatFits());
          _drainDownloadQueue();
          _showSpaceNotice();
        });
    _trackTransfer(itemId, transfer);
  }

  /// Returns a transfer from the last run to the front of the queue when it
  /// stopped for something that can pass. False when it failed for good.
  Future<bool> _putAdoptedBack(
    String itemId,
    String savePath,
    Object error,
  ) async {
    final reason = await _waitAfterFailure(error);
    if (reason == null) return false;
    await _queueWrites;
    final row = await _offlineRepo.getQueuedDownload(
      serverId: _serverId,
      userId: _userId,
      itemId: itemId,
    );
    if (row == null) return false;
    await _discardUnfinished(itemId, savePath);
    _putBack(
      _QueuedDownload.fromRow(row)..order = 0,
      reason.isStorage
          ? await _waitForMoreSpace(itemId, (bytes: 0, growth: 0))
          : _MustWaitException(reason),
    );
    return true;
  }

  /// Detaches app-lifetime listeners when this instance is replaced after a
  /// server switch. Unlike [dispose], in-flight downloads are meant to keep
  /// running, so the HTTP client stays open. Downloads that haven't started
  /// stay in the saved queue for the account's next instance.
  void detachFromGlobalState() {
    _replaced = true;
    _stopHoldingQueue();
    _clearPending();
    for (final itemId in _preparing) {
      _cancelTokens[itemId]?.cancel();
    }
    notifyListeners();
    _prefs.removeListener(_onPreferencesChanged);
    _coordinator?.detach(statusHandler: _onTaskStatus);
  }

  @override
  void dispose() {
    _replaced = true;
    _stopHoldingQueue();
    _prefs.removeListener(_onPreferencesChanged);
    _coordinator?.detach(statusHandler: _onTaskStatus);
    cancelAll();
    _disposed = true;
    _notifyTimer?.cancel();
    _notifyTimer = null;
    _rateRefreshTimer?.cancel();
    _rateRefreshTimer = null;
    _downloadDio.close();
    super.dispose();
  }
}
