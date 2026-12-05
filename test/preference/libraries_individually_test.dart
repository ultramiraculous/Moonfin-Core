import 'package:flutter_test/flutter_test.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The Apple TV cases run with --dart-define=MOONFIN_TVOS=true.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<UserPreferences> prefsWith(Map<String, Object> values) async {
    SharedPreferences.setMockInitialValues({
      'pref_last_server_id': 'server1',
      'pref_last_user_id': 'user1',
      for (final MapEntry(:key, :value) in values.entries)
        '${key}_server1_user1': value,
    });
    final store = PreferenceStore();
    await store.init();
    return UserPreferences(store);
  }

  test('libraries show individually by default on Apple TV only', () async {
    final prefs = await prefsWith({});
    expect(prefs.librariesShownIndividually, PlatformDetection.isAppleTV);
    expect(prefs.get(UserPreferences.showLibrariesIndividually), isFalse);
  });

  test('a synced off that nobody picked here still shows them', () async {
    final prefs = await prefsWith({'pref_show_libraries_individually': false});
    expect(prefs.librariesShownIndividually, PlatformDetection.isAppleTV);
  });

  test('turning it off on this device keeps it off', () async {
    final prefs = await prefsWith({
      'pref_show_libraries_individually': false,
      'pref_show_libraries_individually_picked': true,
    });
    expect(prefs.librariesShownIndividually, isFalse);
  });

  test('a Moonbase admin default keeps a synced off', () async {
    final prefs = await prefsWith({
      'pref_show_libraries_individually': false,
      'pref_show_libraries_individually_admin_default': true,
    });
    expect(prefs.librariesShownIndividually, isFalse);
  });

  test('a synced on is used everywhere', () async {
    final prefs = await prefsWith({'pref_show_libraries_individually': true});
    expect(prefs.librariesShownIndividually, isTrue);
  });
}
