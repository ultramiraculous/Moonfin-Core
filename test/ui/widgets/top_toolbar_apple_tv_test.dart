import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/session_repository.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/data/models/aggregated_library.dart';
import 'package:moonfin/data/repositories/user_views_repository.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/preference/seerr_preferences.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/widgets/navigation_layout.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:moonfin/ui/widgets/top_toolbar.dart';
import 'package:moonfin/util/game_library.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:playback_core/playback_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeUserRepository extends Fake implements UserRepository {
  @override
  User? get currentUser => null;

  @override
  Stream<User?> get currentUserStream => const Stream.empty();
}

class _FakeUserViewsRepository extends ChangeNotifier
    implements UserViewsRepository {
  List<AggregatedLibrary> views = [];

  @override
  Future<List<AggregatedLibrary>> getUserViews() async => views;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakePluginSyncService extends ChangeNotifier
    implements PluginSyncService {
  @override
  bool get seerrAvailable => false;

  @override
  bool get seerrEntryAvailable => false;

  @override
  bool get calendarAvailable => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSessionRepository extends Fake implements SessionRepository {
  @override
  String? get activeUserId => null;
}

class _FakePlaybackManager extends Fake implements PlaybackManager {
  @override
  final PlayerState state = PlayerState();

  @override
  final QueueService queueService = QueueService();
}

Widget _host(Widget chrome) {
  return MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: chrome),
  );
}

FocusNode _focusOf(WidgetTester tester, String key) => tester
    .widget<Focus>(
      find
          .descendant(
            of: find.byKey(ValueKey(key)),
            matching: find.byType(Focus),
          )
          .first,
    )
    .focusNode!;

final _caption = find.byKey(const ValueKey('nav_focus_caption'));
final _marker = find.byKey(const ValueKey('nav_page_marker'));

/// The fixed-slot cases run with --dart-define=MOONFIN_TVOS=true.
void main() {
  const appleTvOnly = !PlatformDetection.isAppleTV;

  setUp(() async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    final getIt = GetIt.instance;
    getIt.registerSingleton<PreferenceStore>(store);
    getIt.registerSingleton<UserPreferences>(UserPreferences(store));
    getIt.registerSingleton<UserRepository>(_FakeUserRepository());
    getIt.registerSingleton<UserViewsRepository>(_FakeUserViewsRepository());
    getIt.registerSingleton<PluginSyncService>(_FakePluginSyncService());
    getIt.registerSingleton<SeerrPreferences>(
      SeerrPreferences(store, _FakeSessionRepository()),
    );
    getIt.registerSingleton<PlaybackManager>(_FakePlaybackManager());
    getIt.registerSingleton<GameLibraryRegistry>(GameLibraryRegistry());
  });

  tearDown(() async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic);
    NavigationLayout.chromeFocusRoots.clear();
    await GetIt.instance.reset();
  });

  Future<void> pumpToolbar(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _host(const TopToolbar(activeRoute: Destinations.home)),
    );
    await tester.pump();
  }

  const barKeys = [
    'toolbar_home',
    'toolbar_search',
    'toolbar_shuffle',
    'toolbar_genres',
    'toolbar_favorites',
    'toolbar_settings',
  ];

  testWidgets('buttons keep their place as focus moves along the bar', (
    tester,
  ) async {
    (GetIt.instance<UserViewsRepository>() as _FakeUserViewsRepository).views =
        const [
          AggregatedLibrary(
            id: 'movies',
            name: 'Movies',
            collectionType: 'movies',
            serverId: 's1',
          ),
        ];
    await pumpToolbar(tester);
    await tester.pump();
    final keys = [...barKeys];
    keys.insert(keys.length - 1, 'toolbar_libraries_trigger');
    List<double> iconCentres(WidgetTester tester) => [
      for (final key in keys) tester.getCenter(find.byKey(ValueKey(key))).dx,
    ];
    final before = iconCentres(tester);

    for (final key in keys) {
      _focusOf(tester, key).requestFocus();
      await tester.pumpAndSettle();
      expect(iconCentres(tester), before, reason: 'focus on $key');
    }
  }, skip: appleTvOnly);

  testWidgets('the focused button names itself in a caption under the bar', (
    tester,
  ) async {
    await pumpToolbar(tester);
    expect(_caption, findsNothing);

    _focusOf(tester, 'toolbar_search').requestFocus();
    await tester.pumpAndSettle();
    expect(_caption, findsOneWidget);
    expect(
      find.descendant(of: _caption, matching: find.text('Search')),
      findsOneWidget,
    );
    final searchButton = find.byKey(const ValueKey('toolbar_search'));
    expect(
      tester.getTopLeft(_caption).dy,
      greaterThan(tester.getBottomLeft(searchButton).dy),
    );
    expect(
      tester.getCenter(_caption).dx,
      moreOrLessEquals(tester.getCenter(searchButton).dx, epsilon: 0.5),
    );

    _focusOf(tester, 'toolbar_shuffle').requestFocus();
    await tester.pump();
    expect(tester.widgetList(_caption).length, lessThanOrEqualTo(1));
    await tester.pump();
    expect(_caption, findsOneWidget);
    expect(
      find.descendant(of: _caption, matching: find.text('Surprise me')),
      findsOneWidget,
    );

    _focusOf(tester, 'toolbar_shuffle').unfocus();
    await tester.pumpAndSettle();
    expect(_caption, findsNothing);
  }, skip: appleTvOnly);

  testWidgets('the current page stays marked while focus is elsewhere', (
    tester,
  ) async {
    await pumpToolbar(tester);
    final home = find.byKey(const ValueKey('toolbar_home'));
    expect(find.descendant(of: home, matching: _marker), findsOneWidget);

    _focusOf(tester, 'toolbar_home').requestFocus();
    await tester.pumpAndSettle();
    expect(_marker, findsNothing);

    _focusOf(tester, 'toolbar_search').requestFocus();
    await tester.pumpAndSettle();
    expect(find.descendant(of: home, matching: _marker), findsOneWidget);
  });
}
