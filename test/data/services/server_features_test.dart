import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin/auth/models/server.dart';
import 'package:moonfin/auth/repositories/server_repository.dart';
import 'package:moonfin/data/services/server_features.dart';
import 'package:server_core/server_core.dart';

class _Servers extends Fake implements ServerRepository {
  @override
  Server? getServer(String id) => id == 'old'
      ? Server(
          id: 'old',
          name: 'Media',
          address: 'http://media',
          version: '10.9.11',
          serverType: ServerType.jellyfin,
          dateAdded: DateTime(2026),
        )
      : null;
}

class _Client extends Fake implements MediaServerClient {
  @override
  ServerType get serverType => ServerType.jellyfin;
}

void main() {
  setUp(() => GetIt.instance.registerSingleton<ServerRepository>(_Servers()));
  tearDown(() => GetIt.instance.reset());

  test('uses the version saved for the server', () {
    final features = featuresForServer(_Client(), 'old');
    expect(features.serverVersion, '10.9.11');
    expect(features.supportsHasSegments, isFalse);
  });

  test('falls back to the client features for an unknown server', () {
    expect(featuresForServer(_Client(), 'missing').supportsHasSegments, isTrue);
    expect(featuresForServer(_Client(), null).supportsHasSegments, isTrue);
  });
}
