import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/services/media_segment_service.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

import '../../util/media_segment_fakes.dart';

class _Playback extends Fake implements PlaybackManager {
  final _resolved = StreamController<
    ({String itemId, StreamResolutionResult resolution})
  >.broadcast();

  String? itemId;
  StreamResolutionResult? resolution;

  void resolve(String id, {bool? hasSegments}) {
    itemId = id;
    resolution = StreamResolutionResult(
      streamUrl: 'http://server/$id',
      mediaSourceId: id,
      playMethod: StreamPlayMethod.directPlay,
      hasSegments: hasSegments,
    );
    _resolved.add((itemId: id, resolution: resolution!));
  }

  @override
  String? get currentResolutionItemId => itemId;

  @override
  StreamResolutionResult? get currentResolution => resolution;

  @override
  Stream<({String itemId, StreamResolutionResult resolution})>
  get resolvedStream => _resolved.stream;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late UserPreferences prefs;
  late FakeClient client;
  late _Playback playback;

  final intro = segmentJson(
    id: 'intro',
    type: 'Intro',
    startMs: 0,
    endMs: 60000,
  );

  setUp(() async {
    prefs = await testPrefs();
    await prefs.set(UserPreferences.mediaSegmentActions, 'intro:skip');
    client = FakeClient();
    client.items.segments = [intro];
    playback = _Playback();
  });

  MediaSegmentService service({
    ServerType type = ServerType.jellyfin,
    String version = '10.10.7',
  }) => MediaSegmentService(
    client,
    FeatureDetector(serverType: type, serverVersion: version),
    prefs,
  );

  test('skips the request when the source has no segments', () async {
    playback.resolve('ep1', hasSegments: false);
    final svc = service();
    await svc.loadSegments('ep1', playback: playback);
    expect(client.items.segmentRequests, 0);
    expect(svc.segments, isEmpty);
  });

  test('loads segments the source has, and skips the intro', () async {
    playback.resolve('ep1', hasSegments: true);
    final svc = service();
    await svc.loadSegments('ep1', playback: playback);
    expect(client.items.segmentRequests, 1);
    expect(svc.checkPosition(Duration.zero).shouldSkip, isTrue);
  });

  test('requests as before when the server does not say', () async {
    playback.resolve('ep1');
    final svc = service();
    await svc.loadSegments('ep1', playback: playback);
    expect(client.items.segmentRequests, 1);
    expect(svc.segments, hasLength(1));
  });

  test('waits for the item to resolve before deciding', () async {
    playback.resolve('ep0', hasSegments: true);
    final svc = service();
    final load = svc.loadSegments('ep1', playback: playback);
    await Future<void>.delayed(Duration.zero);
    expect(client.items.segmentRequests, 0);
    playback.resolve('ep1', hasSegments: false);
    await load;
    expect(client.items.segmentRequests, 0);
    expect(svc.segments, isEmpty);
  });

  test('a newer load drops one still waiting', () async {
    final svc = service();
    final stale = svc.loadSegments('ep1', playback: playback);
    final current = svc.loadSegments('ep2', playback: playback);
    playback.resolve('ep2', hasSegments: true);
    await Future.wait([stale, current]);
    expect(client.items.segmentRequests, 1);
    expect(svc.segments, hasLength(1));
  });

  test('servers before 10.10 always request', () async {
    playback.resolve('ep1', hasSegments: false);
    final svc = service(version: '10.9.11');
    await svc.loadSegments('ep1', playback: playback);
    expect(client.items.segmentRequests, 1);
  });

  test('other servers request without waiting', () async {
    final svc = service(type: ServerType.emby, version: '4.9.1.0');
    await svc.loadSegments('ep1', playback: playback);
    expect(client.items.segmentRequests, 1);
  });
}
