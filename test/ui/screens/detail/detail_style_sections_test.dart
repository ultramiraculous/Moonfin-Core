import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/preference/detail_section_layout.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/ui/screens/detail/detail_screen_picker.dart';

bool draws(
  DetailScreenStyle style,
  String type,
  DetailSection section, {
  bool quickLook = false,
  bool detailsTree = false,
}) => detailScreenDraws(
  pickDetailScreen(
    type: type,
    style: style,
    quickLook: quickLook,
    detailsTree: detailsTree,
  ),
  section,
);

void main() {
  const minimalist = DetailScreenStyle.minimalist;
  const stage = DetailScreenStyle.stage;

  test(
    'Minimalist has no cast, recommendations or reviews on its own pages',
    () {
      for (final type in ['Movie', 'Series', 'Season', 'Episode']) {
        for (final section in [
          DetailSection.cast,
          DetailSection.moreLikeThis,
          DetailSection.reviews,
        ]) {
          expect(
            draws(minimalist, type, section),
            isFalse,
            reason: '$type $section',
          );
        }
      }
      expect(draws(minimalist, 'Movie', DetailSection.extras), isTrue);
    },
  );

  test('a type a style hands on is judged by the page that draws it', () {
    expect(
      draws(minimalist, 'MusicArtist', DetailSection.moreLikeThis),
      isTrue,
    );
    expect(draws(stage, 'Person', DetailSection.reviews), isTrue);
  });

  test('Stage draws the cast but not reviews, and Quick Look neither', () {
    expect(draws(stage, 'Movie', DetailSection.cast), isTrue);
    expect(draws(stage, 'Movie', DetailSection.reviews), isFalse);
    expect(draws(stage, 'Movie', DetailSection.cast, quickLook: true), isFalse);
  });

  test('a theme tree is taken to show every section', () {
    expect(
      draws(minimalist, 'Movie', DetailSection.cast, detailsTree: true),
      isTrue,
    );
  });
}
