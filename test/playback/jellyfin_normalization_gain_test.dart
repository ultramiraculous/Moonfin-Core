import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';
import 'package:playback_jellyfin/playback_jellyfin.dart';
import 'package:server_core/server_core.dart';

/// Answers like Jellyfin does for a song: the loudness gain lives on the item,
/// and none of the media streams carry it.
class _SongPlaybackApi extends Fake implements PlaybackApi {
  @override
  Future<Map<String, dynamic>> getPlaybackInfo(
    String itemId, {
    Map<String, dynamic>? requestBody,
    String? userId,
    int? startTimeTicks,
    bool waitForMediaProbe = false,
  }) async {
    return {
      'PlaySessionId': 'ps1',
      'MediaSources': [
        {
          'Id': itemId,
          'Container': 'mp3',
          'Path': '/music/$itemId.mp3',
          'SupportsDirectPlay': true,
          'SupportsDirectStream': true,
          'SupportsTranscoding': true,
          'MediaStreams': [
            {'Type': 'Audio', 'Codec': 'mp3', 'Index': 0},
          ],
        },
      ],
    };
  }
}

class _FakeClient extends Fake implements MediaServerClient {
  @override
  final PlaybackApi playbackApi = _SongPlaybackApi();
  @override
  String get baseUrl => 'https://server';
  @override
  String? get accessToken => 'token';
  @override
  String? get userId => 'u1';
  @override
  DeviceInfo get deviceInfo => const DeviceInfo(
    id: 'd',
    name: 'test',
    appName: 'Moonfin',
    appVersion: '1',
  );
}

Future<double?> _gainFor(Map<String, dynamic> song) async {
  final resolver = JellyfinMediaStreamResolver(_FakeClient());
  final result = await resolver.resolve(song);
  return result.normalizationGainDb;
}

void main() {
  test('uses the track gain from the item', () async {
    expect(
      await _gainFor({
        'Id': 's1',
        'Type': 'Audio',
        'NormalizationGain': -8,
        'AlbumNormalizationGain': -7.9,
      }),
      -8,
    );
  });

  test('falls back to the album gain when the track has none', () async {
    expect(
      await _gainFor({
        'Id': 's1',
        'Type': 'Audio',
        'AlbumNormalizationGain': 3.5,
      }),
      3.5,
    );
  });

  test('has no gain when the server sent none', () async {
    expect(await _gainFor({'Id': 's1', 'Type': 'Audio'}), isNull);
  });

  test('reads the gain from a wrapped item', () {
    expect(
      MediaStreamResolver.extractItemNormalizationGainDb(
        _Wrapped({'NormalizationGain': 2.25}),
      ),
      2.25,
    );
    expect(MediaStreamResolver.extractItemNormalizationGainDb(null), isNull);
  });
}

class _Wrapped {
  _Wrapped(this.rawData);
  final Map<String, dynamic> rawData;
}
