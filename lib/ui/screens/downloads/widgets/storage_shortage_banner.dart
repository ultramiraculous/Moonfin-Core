import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin_design/moonfin_design.dart';

import '../../../../data/services/download_service.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../util/platform_detection.dart';
import '../../../widgets/status_banner_pill.dart';

/// Says that queued downloads don't fit, and offers the ways to make room.
/// Takes no space while everything fits.
class StorageShortageBanner extends StatelessWidget {
  const StorageShortageBanner({
    super.key,
    required this.onChangeLimit,
    this.onFreeUpSpace,
  });

  final VoidCallback onChangeLimit;

  /// Null when there is nothing saved to delete.
  final VoidCallback? onFreeUpSpace;

  @override
  Widget build(BuildContext context) {
    if (!GetIt.instance.isRegistered<DownloadService>()) {
      return const SizedBox.shrink();
    }
    final service = GetIt.instance<DownloadService>();
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final shortage = service.storageShortage;
        if (shortage == null) return const SizedBox.shrink();
        final l10n = AppLocalizations.of(context);
        final overLimit = shortage.reason == DownloadWait.storageLimit;
        final tint = AppColorScheme.statusRequested;
        // The storage line and the tabs hand a remote's focus straight to each
        // other, so on TV the banner only informs.
        final actions = PlatformDetection.isTV
            ? const <Widget>[]
            : [
                if (onFreeUpSpace != null)
                  BannerActionCapsule(
                    label: l10n.downloadFreeUpSpace,
                    tint: tint,
                    onTap: onFreeUpSpace!,
                  ),
                if (overLimit)
                  BannerActionCapsule(
                    label: l10n.downloadChangeLimit,
                    tint: tint,
                    onTap: onChangeLimit,
                  ),
              ];

        return Container(
          width: double.infinity,
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: tint.withValues(alpha: 0.12),
            borderRadius: AppRadius.circular(12),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.sd_card_alert_outlined, size: 20, color: tint),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      overLimit
                          ? l10n.downloadStorageLimitTitle
                          : l10n.autoDownloadStorageFull,
                      style: TextStyle(
                        color: AppColorScheme.onSurface,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      l10n.downloadsWaitingForSpace(shortage.count),
                      style: TextStyle(
                        color: AppColorScheme.onSurface.withValues(alpha: 0.7),
                        fontSize: 12.5,
                      ),
                    ),
                    if (actions.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Wrap(spacing: 8, runSpacing: 8, children: actions),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
