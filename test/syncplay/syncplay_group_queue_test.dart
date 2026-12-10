import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/syncplay/syncplay_manager.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

class _TestBackend extends Fake implements PlayerBackend {
  final positions = StreamController<Duration>.broadcast(sync: true);
  final playingController = StreamController<bool>.broadcast(sync: true);
  final bufferingController = StreamController<bool>.broadcast(sync: true);
  bool playing = false;
  Duration currentPosition = Duration.zero;
  Duration currentDuration = Duration.zero;

  void emitPosition(Duration position) {
    currentPosition = position;
    positions.add(position);
  }

  @override
  Duration get position => currentPosition;

  @override
  Duration get duration => currentDuration;

  @override
  Duration get buffer => Duration.zero;

  @override
  bool get isPlaying => playing;

  @override
  bool get playWhenReady => playing;

  @override
  double get playbackSpeed => 1.0;

  @override
  bool get isBuffering => false;

  @override
  Stream<Duration> get positionStream => positions.stream;

  @override
  Stream<Duration> get durationStream => const Stream<Duration>.empty();

  @override
  Stream<Duration> get bufferStream => const Stream<Duration>.empty();

  @override
  Stream<bool> get playingStream => playingController.stream;

  @override
  Stream<bool> get bufferingStream => bufferingController.stream;

  @override
  Stream<bool> get completedStream => const Stream<bool>.empty();

  @override
  Stream<Map<String, dynamic>>? get errorStream => null;

  @override
  bool get supportsRuntimeTrackSelection => false;

  @override
  bool get supportsDirectPlayAudioSwitch => false;

  @override
  bool get canRenderBitmapSubtitles => false;

  @override
  bool get requiresStartupMediaReadyCheck => false;

  @override
  bool get nativelyHandlesStartPosition => true;

  @override
  Map<String, dynamic> getDeviceProfile({
    bool useProgressiveTranscode = false,
  }) => <String, dynamic>{};

  @override
  Future<void> play(
    dynamic mediaItem, {
    Duration startPosition = Duration.zero,
  }) async {
    currentPosition = startPosition;
    playing = true;
  }

  @override
  Future<void> pause() async => playing = false;

  @override
  Future<void> resume() async => playing = true;

  @override
  Future<void> stop() async => playing = false;

  @override
  Future<void> setSubtitleRendererMode(SubtitleRendererMode mode) async {}

  @override
  Future<void> waitForTracksReady() async {}

  @override
  void dispose() {
    positions.close();
    playingController.close();
    bufferingController.close();
  }
}

class _TestResolver extends MediaStreamResolver {
  @override
  Future<StreamResolutionResult> resolve(
    dynamic mediaItem, {
    Map<String, dynamic>? deviceProfile,
    int? maxStreamingBitrate,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    int? startTimeTicks,
    String? mediaSourceId,
    bool pinMediaSource = false,
    bool enableDirectPlay = true,
    bool enableDirectStream = true,
    bool enableTranscoding = true,
  }) async => StreamResolutionResult(
    streamUrl: 'https://example.test/stream',
    mediaSourceId: 'source',
    playSessionId: 'session',
    playMethod: StreamPlayMethod.directStream,
  );
}

class _TestService extends Fake implements PlayerService {
  final stops = <Duration>[];

  @override
  Future<void> onPlaybackStart(
    dynamic mediaItem,
    StreamResolutionResult resolution, {
    int? positionTicks,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
  }) async {}

  @override
  Future<void> onPlaybackProgress(
    dynamic mediaItem,
    StreamResolutionResult resolution,
    Duration position, {
    bool isPaused = false,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    int? volumeLevel,
    bool? isMuted,
  }) async {}

  @override
  Future<void> onPlaybackStop(
    dynamic mediaItem,
    StreamResolutionResult resolution,
    Duration position, {
    bool releaseLiveStream = true,
  }) async => stops.add(position);

  @override
  Future<void> closeLiveStream(String liveStreamId) async {}

  @override
  Future<void> stopTranscoding(StreamResolutionResult resolution) async {}

  @override
  void dispose() {}
}

class _FakeSyncPlayApi extends Fake implements SyncPlayApi {
  final List<List<String>> newQueues = [];

  @override
  Future<UtcTimeResponse> getUtcTime() async => const UtcTimeResponse(
    requestReceptionTimeMs: 1000,
    responseTransmissionTimeMs: 1000,
  );

  @override
  Future<void> setNewQueue({
    required List<String> itemIds,
    required int startIndex,
    required int startPositionTicks,
  }) async => newQueues.add(itemIds);

  @override
  Future<void> sendPing(int ping) async {}

  @override
  Future<void> sendReady({
    required bool isPlaying,
    required String playlistItemId,
    required int positionTicks,
    DateTime? when,
  }) async {}

  @override
  Future<void> leaveGroup() async {}
}

class _FakeItemsApi extends Fake implements ItemsApi {
  final Set<String> failing = {};
  final List<String> requested = [];

  @override
  Future<Map<String, dynamic>> getItem(
    String itemId, {
    String? mediaSourceId,
    String? fields,
  }) async {
    requested.add(itemId);
    if (failing.contains(itemId)) throw Exception('not found');
    return {'Id': itemId, 'Type': 'Episode'};
  }
}

class _MockMediaServerClient extends Mock implements MediaServerClient {}

class _FakeClientFactory extends Fake implements MediaServerClientFactory {
  _FakeClientFactory(this._clients);

  final Map<String, MediaServerClient> _clients;

  @override
  Map<String, MediaServerClient> get clients => _clients;

  @override
  String serverIdOf(MediaServerClient client) {
    for (final entry in _clients.entries) {
      if (identical(entry.value, client)) return entry.key;
    }
    return client.baseUrl;
  }
}

class _FakeUserPreferences extends Fake
    with ChangeNotifier
    implements UserPreferences {
  @override
  T get<T>(Preference<T> preference) => preference.defaultValue;
}

SyncPlayGroupUpdate _queueUpdate(
  List<String> itemIds,
  int playingIndex, {
  SyncPlayQueueUpdateReason reason = SyncPlayQueueUpdateReason.setCurrentItem,
}) {
  return SyncPlayGroupUpdate(
    groupId: 'g1',
    type: SyncPlayGroupUpdateType.playQueue,
    payload: SyncPlayPlayQueuePayload(
      SyncPlayPlayQueueUpdate(
        reason: reason,
        lastUpdate: '2026-01-01T00:00:00.000Z',
        playlist: [
          for (final id in itemIds)
            SyncPlayQueueItem(itemId: id, playlistItemId: 'pl-$id'),
        ],
        playingItemIndex: playingIndex,
        startPositionTicks: 0,
        isPlaying: false,
        shuffleMode: SyncPlayShuffleMode.sorted,
        repeatMode: SyncPlayRepeatMode.repeatNone,
      ),
    ),
  );
}

String? _currentId(PlaybackManager manager) =>
    (manager.queueService.currentItem as AggregatedItem?)?.id;

void main() {
  late _TestBackend backend;
  late PlaybackManager playbackManager;
  late _FakeSyncPlayApi syncPlayApi;
  late _FakeItemsApi itemsApi;
  late SyncPlayManager syncPlayManager;

  setUp(() async {
    await GetIt.instance.reset();
    backend = _TestBackend();
    playbackManager = PlaybackManager()
      ..setBackend(backend)
      ..setResolver(_TestResolver())
      ..setPlayerService(_TestService());

    syncPlayApi = _FakeSyncPlayApi();
    itemsApi = _FakeItemsApi();
    final client = _MockMediaServerClient();
    when(() => client.baseUrl).thenReturn('http://jf');
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    when(() => client.syncPlayApi).thenReturn(syncPlayApi);
    when(() => client.itemsApi).thenReturn(itemsApi);
    GetIt.instance.registerSingleton<MediaServerClientFactory>(
      _FakeClientFactory({'server1': client}),
    );
    GetIt.instance.registerSingleton<MediaServerClient>(client);

    syncPlayManager = SyncPlayManager(playbackManager, _FakeUserPreferences());
    syncPlayManager.handleGroupUpdate(
      const SyncPlayGroupUpdate(
        groupId: 'g1',
        type: SyncPlayGroupUpdateType.groupJoined,
        payload: SyncPlayGroupJoinedPayload(
          SyncPlayGroupInfo(
            groupId: 'g1',
            groupName: 'Group',
            state: SyncPlayGroupState.paused,
          ),
        ),
      ),
    );
  });

  tearDown(() async {
    syncPlayManager.dispose();
    playbackManager.dispose();
    await GetIt.instance.reset();
  });

  test('starts the group item when an earlier item fails to load', () async {
    itemsApi.failing.add('ep1');

    syncPlayManager.handleGroupUpdate(_queueUpdate(['ep1', 'ep2', 'ep3'], 1));
    await pumpEventQueue();

    expect(_currentId(playbackManager), 'ep2');
    expect(
      playbackManager.queueService.items.map((i) => (i as AggregatedItem).id),
      ['ep2', 'ep3'],
    );
  });

  test('loads nothing when the group item fails to load', () async {
    itemsApi.failing.add('ep2');

    syncPlayManager.handleGroupUpdate(_queueUpdate(['ep1', 'ep2', 'ep3'], 1));
    await pumpEventQueue();

    expect(playbackManager.queueService.items, isEmpty);
  });

  test('reuses loaded items when the group moves to the next item', () async {
    syncPlayManager.handleGroupUpdate(_queueUpdate(['ep1', 'ep2', 'ep3'], 0));
    await pumpEventQueue();
    expect(itemsApi.requested, ['ep1', 'ep2', 'ep3']);
    itemsApi.requested.clear();

    syncPlayManager.handleGroupUpdate(
      _queueUpdate(
        ['ep1', 'ep2', 'ep3', 'ep4'],
        1,
        reason: SyncPlayQueueUpdateReason.nextItem,
      ),
    );
    await pumpEventQueue();

    expect(_currentId(playbackManager), 'ep2');
    expect(itemsApi.requested, ['ep4']);
  });

  group('next-season prefetch', () {
    late Completer<void> prefetchGate;

    setUp(() {
      prefetchGate = Completer<void>();
      playbackManager.setNextSeasonItemsProvider((item, queue, index) async {
        await prefetchGate.future;
        return [AggregatedItem(id: 's2e1', serverId: 'server1', rawData: {})];
      });
    });

    test('is not pushed to the group', () async {
      syncPlayManager.handleGroupUpdate(_queueUpdate(['ep1', 'ep2'], 1));
      await pumpEventQueue();
      prefetchGate.complete();
      await pumpEventQueue();
      expect(playbackManager.queueService.length, 3);

      await Future<void>.delayed(const Duration(milliseconds: 500));

      expect(syncPlayApi.newQueues, isEmpty);
    });

    test('still lets a queued item through', () async {
      syncPlayManager.handleGroupUpdate(_queueUpdate(['ep1', 'ep2'], 1));
      await pumpEventQueue();
      prefetchGate.complete();
      await pumpEventQueue();

      playbackManager.queueService.addToQueue(
        AggregatedItem(id: 'movie', serverId: 'server1', rawData: {}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));

      expect(syncPlayApi.newQueues, [
        ['ep1', 'ep2', 's2e1', 'movie'],
      ]);
    });
  });
}
