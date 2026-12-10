import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../util/platform_detection.dart';
import '../models/media_bar_slide_item.dart';

/// Keeps the media bar's slides on disk so a cold start shows them at once
/// while the bar loads in the background. One slot, so another server, user
/// or bar setting reads as a miss. Image URLs are saved without the access
/// token, which [read] puts back. Never throws to the caller.
class MediaBarCacheStore {
  static const _fileName = 'media_bar_cache.json';

  static const _tokenPlaceholder = '{moonfin-token}';

  static const _urlKeys = ['backdropUrl', 'bannerUrl', 'logoUrl', 'posterUrl'];

  static const _maxAge = Duration(days: 3);

  Future<File> _file() async {
    final dir = PlatformDetection.isAppleTV
        ? await getApplicationCacheDirectory()
        : await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }

  /// The slides saved under [cacheKey], or null on any miss.
  Future<List<MediaBarSlideItem>?> read(
    String cacheKey, {
    String? token,
  }) async {
    try {
      final file = await _file();
      if (!file.existsSync()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map || decoded['key'] != cacheKey) return null;
      final savedAt = decoded['savedAt'];
      if (savedAt is! int) return null;
      final age = DateTime.now().millisecondsSinceEpoch - savedAt;
      if (age < 0 || age > _maxAge.inMilliseconds) return null;
      final slides = [
        for (final raw in (decoded['slides'] as List?) ?? const [])
          if (raw is Map)
            ?MediaBarSlideItem.fromJson(
              _mapUrls(raw.cast<String, dynamic>(), (u) => _restore(u, token)),
            ),
      ];
      return slides.isEmpty ? null : slides;
    } catch (_) {
      return null;
    }
  }

  Future<void> _lastWrite = Future.value();

  /// Writes land in the order they were asked for, so a slower older write
  /// never lands on top of a newer one.
  Future<void> write(
    String cacheKey,
    List<MediaBarSlideItem> slides, {
    String? token,
  }) {
    if (slides.isEmpty) return _lastWrite;
    final payload = jsonEncode({
      'key': cacheKey,
      'savedAt': DateTime.now().millisecondsSinceEpoch,
      'slides': [
        for (final slide in slides)
          _mapUrls(slide.toJson(), (u) => _hide(u, token)),
      ],
    });
    return _lastWrite = _lastWrite.then((_) async {
      try {
        await (await _file()).writeAsString(payload, flush: true);
      } catch (_) {}
    });
  }

  static Map<String, dynamic> _mapUrls(
    Map<String, dynamic> json,
    String? Function(String url) map,
  ) => {
    ...json,
    for (final key in _urlKeys)
      if (json[key] case final String url) key: map(url),
  };

  static String _hide(String url, String? token) {
    if (token == null || token.isEmpty) return url;
    return url
        .replaceAll(Uri.encodeQueryComponent(token), _tokenPlaceholder)
        .replaceAll(token, _tokenPlaceholder);
  }

  /// Null when the URL needs a token and there is none to put back.
  static String? _restore(String url, String? token) {
    if (!url.contains(_tokenPlaceholder)) return url;
    if (token == null || token.isEmpty) return null;
    return url.replaceAll(_tokenPlaceholder, Uri.encodeQueryComponent(token));
  }
}
