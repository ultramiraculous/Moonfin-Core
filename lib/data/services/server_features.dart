import 'package:get_it/get_it.dart';
import 'package:server_core/server_core.dart';

import '../../auth/repositories/server_repository.dart';

/// [client]'s features with the version saved for [serverId], so flags gated
/// on a server version see the real one.
FeatureDetector featuresForServer(MediaServerClient client, String? serverId) {
  final server =
      serverId != null &&
          serverId.isNotEmpty &&
          GetIt.instance.isRegistered<ServerRepository>()
      ? GetIt.instance<ServerRepository>().getServer(serverId)
      : null;
  if (server == null) return client.features;
  return FeatureDetector(
    serverType: client.serverType,
    serverVersion: server.version,
  );
}
