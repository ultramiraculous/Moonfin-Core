import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/preference/detail_section_layout.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/ui/screens/detail/detail_layout_metrics.dart';

void main() {
  const minimalist = DetailScreenStyle.minimalist;
  const stage = DetailScreenStyle.stage;
  const quickLook = DetailScreenStyle.quickLook;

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
            detailStyleDrawsSection(minimalist, type, section),
            isFalse,
            reason: '$type $section',
          );
        }
      }
      expect(
        detailStyleDrawsSection(minimalist, 'Movie', DetailSection.extras),
        isTrue,
      );
    },
  );

  test('a type a style hands on is judged by the style that draws it', () {
    expect(
      detailStyleDrawing(minimalist, 'MusicArtist'),
      DetailScreenStyle.spotlight,
    );
    expect(
      detailStyleDrawing(minimalist, 'Playlist'),
      DetailScreenStyle.modern,
    );
    expect(detailStyleDrawing(stage, 'Person'), DetailScreenStyle.modern);
    expect(
      detailStyleDrawsSection(
        minimalist,
        'MusicArtist',
        DetailSection.moreLikeThis,
      ),
      isTrue,
    );
  });

  test('Stage draws the cast but not reviews, and Quick Look neither', () {
    expect(detailStyleDrawsSection(stage, 'Movie', DetailSection.cast), isTrue);
    expect(
      detailStyleDrawsSection(stage, 'Movie', DetailSection.reviews),
      isFalse,
    );
    expect(
      detailStyleDrawsSection(quickLook, 'Movie', DetailSection.cast),
      isFalse,
    );
  });
}
