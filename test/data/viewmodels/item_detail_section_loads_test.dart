import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/repositories/item_mutation_repository.dart';
import 'package:moonfin/data/repositories/mdblist_repository.dart';
import 'package:moonfin/data/repositories/tmdb_repository.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/data/services/user_data_sync.dart';
import 'package:moonfin/data/utils/blocked_ratings.dart';
import 'package:moonfin/data/viewmodels/item_detail_view_model.dart';
import 'package:moonfin/preference/detail_section_layout.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Client extends Mock implements MediaServerClient {}

class _PluginSyncService extends Mock implements PluginSyncService {}

/// Answers from [items] and records every item asked for.
class _ItemsApi extends Fake implements ItemsApi {
  _ItemsApi(this.items);

  final Map<String, Map<String, dynamic>> items;
  final asked = <String>[];

  @override
  Future<Map<String, dynamic>> getItem(
    String itemId, {
    String? fields,
    String? mediaSourceId,
  }) async {
    asked.add(itemId);
    final item = items[itemId];
    if (item == null) throw StateError('no item $itemId');
    return item;
  }

  @override
  Future<Map<String, dynamic>> getEpisodes(
    String seriesId, {
    String? seasonId,
    String? fields,
  }) async => {'Items': const []};

  @override
  Future<List<Map<String, dynamic>>> getSpecialFeatures(String itemId) async =>
      const [];

  @override
  Future<List<Map<String, dynamic>>> getLocalTrailers(String itemId) async =>
      const [];

  @override
  Future<List<Map<String, dynamic>>> getAncestors(String itemId) async =>
      const [];
}

const _episode = {
  'Id': 'ep-1',
  'Name': 'An episode',
  'Type': 'Episode',
  'SeriesId': 'series-1',
  'SeasonId': 'season-1',
  'ParentIndexNumber': 1,
  'IndexNumber': 2,
};
const _season = {'Id': 'season-1', 'Name': 'Season 1', 'Type': 'Season'};
const _series = {
  'Id': 'series-1',
  'Name': 'A series',
  'Type': 'Series',
  'ProviderIds': {'Tmdb': '100'},
  'People': [
    {'Id': 'p1', 'Name': 'An actor', 'Type': 'Actor'},
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Client client;
  late _ItemsApi itemsApi;
  late UserPreferences prefs;

  setUp(() async {
    await GetIt.instance.reset();
    userDataSync.reset();
    resetParentalFilterCache();
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    prefs = UserPreferences(store);
    GetIt.instance.registerSingleton<UserPreferences>(prefs);
    final pluginSync = _PluginSyncService();
    when(() => pluginSync.seerrAvailable).thenReturn(false);
    GetIt.instance.registerSingleton<PluginSyncService>(pluginSync);
    client = _Client();
    itemsApi = _ItemsApi({
      'ep-1': _episode,
      'season-1': _season,
      'series-1': _series,
    });
    when(() => client.itemsApi).thenReturn(itemsApi);
    when(() => client.baseUrl).thenReturn('http://server');
  });

  tearDown(() async {
    userDataSync.reset();
    resetParentalFilterCache();
    await GetIt.instance.reset();
  });

  ItemDetailViewModel vmFor(String itemId) {
    final tmdbRepository = TmdbRepository(client);
    return ItemDetailViewModel(
      itemId: itemId,
      serverId: 'srv1',
      client: client,
      mutations: ItemMutationRepository(client),
      mdbListRepository: MdbListRepository(client, tmdbRepository),
      tmdbRepository: tmdbRepository,
    );
  }

  test('an episode page asks for its series once', () async {
    final ratings = UserPreferences.detailsRatings;
    await prefs.set(ratings.additionalRatings, true);
    await prefs.set(ratings.episodeRatings!, true);
    await prefs.set(ratings.sources, 'tmdb');

    final vm = vmFor('ep-1');
    await vm.load();
    await pumpEventQueue();

    expect(vm.parentActors.map((p) => p['Name']), ['An actor']);
    expect(itemsApi.asked.where((id) => id == 'series-1'), hasLength(1));
  });

  test('a section the page does not draw is not loaded', () async {
    var drawsCast = false;
    final vm = vmFor('ep-1')
      ..drawsSection = (type, section) =>
          section != DetailSection.cast || drawsCast;
    await vm.load();
    await pumpEventQueue();

    expect(itemsApi.asked, isNot(contains('season-1')));
    expect(vm.parentActors, isEmpty);

    drawsCast = true;
    vm.loadNewlyDrawnSections();
    await pumpEventQueue();

    expect(itemsApi.asked, contains('season-1'));
    expect(vm.parentActors.map((p) => p['Name']), ['An actor']);
  });
}
