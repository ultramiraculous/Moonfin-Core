import '../../data/services/download_service.dart';
import '../../l10n/app_localizations.dart';

/// The status of a queued download, naming what it is waiting for when that is
/// more than its turn.
String queuedDownloadLabel(AppLocalizations l10n, DownloadWait? reason) =>
    switch (reason) {
      null => l10n.queuedDownload,
      DownloadWait.server => l10n.downloadWaitingForServer,
      DownloadWait.wifi => l10n.autoDownloadWaitingForWifi,
      DownloadWait.storageLimit ||
      DownloadWait.deviceStorage => l10n.downloadWaitingForSpace,
    };
