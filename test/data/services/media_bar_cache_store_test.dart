import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/models/media_bar_slide_item.dart';
import 'package:moonfin/data/services/media_bar_cache_store.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.supportPath);

  final String supportPath;

  @override
  Future<String?> getApplicationSupportPath() async => supportPath;
}

const _slide = MediaBarSlideItem(
  itemId: 'movie',
  serverId: 'server',
  title: 'Film',
  backdropUrl: 'http://host/Items/movie/Images/Backdrop?tag=b',
  bannerUrl: 'http://host/Moonfin/Tmdb/Thumb?tmdb=1&ApiKey=secret',
  posterUrl: 'http://host/Items/movie/Images/Primary?tag=p',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory support;
  late MediaBarCacheStore store;

  File cacheFile() => File('${support.path}/media_bar_cache.json');

  setUp(() {
    support = Directory.systemTemp.createTempSync('moonfin_media_bar');
    PathProviderPlatform.instance = _FakePathProvider(support.path);
    store = MediaBarCacheStore();
  });

  tearDown(() {
    if (support.existsSync()) support.deleteSync(recursive: true);
  });

  test('keeps the access token off disk and uses the current one', () async {
    await store.write('key', [_slide], token: 'secret');

    expect(cacheFile().readAsStringSync(), isNot(contains('secret')));

    final items = await store.read('key', token: 'fresh');
    expect(
      items!.single.bannerUrl,
      'http://host/Moonfin/Tmdb/Thumb?tmdb=1&ApiKey=fresh',
    );
    expect(items.single.backdropUrl, _slide.backdropUrl);
  });

  test('drops a URL that needs a token when there is none', () async {
    await store.write('key', [_slide], token: 'secret');

    final items = await store.read('key');

    expect(items!.single.bannerUrl, isNull);
    expect(items.single.posterUrl, _slide.posterUrl);
  });
}
