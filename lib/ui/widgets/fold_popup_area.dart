import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:flutter/widgets.dart';

import '../../util/device_hinge.dart';
import '../../util/platform_detection.dart';

/// Keeps dialogs, sheets and popup menus below the fold while the phone
/// stands half open like a laptop and no keyboard is up.
///
/// Flutter's popup routes lay themselves out with [DisplayFeatureSubScreen],
/// so marking the upper half and the crease as a display feature leaves the
/// lower half as the only sub-screen they can use.
class FoldPopupArea extends StatelessWidget {
  const FoldPopupArea({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final foldY = DeviceHinge.laptopFoldY(context);
    // A keyboard takes the lower half, so popups go back above it.
    final keyboardUp = media.viewInsets.bottom > 0;
    final size = media.size;
    final displayFeatures = foldY == null || keyboardUp
        ? media.displayFeatures
        : [
            ...media.displayFeatures,
            DisplayFeature(
              bounds: Rect.fromLTRB(
                0,
                0,
                size.width,
                foldY + DeviceHinge.creaseGap / 2,
              ),
              type: DisplayFeatureType.hinge,
              state: DisplayFeatureState.postureHalfOpened,
            ),
          ];
    // Always wrapped, so the app below keeps its place in the tree.
    return MediaQuery(
      data: media.copyWith(displayFeatures: displayFeatures),
      child: child,
    );
  }
}

/// [showGeneralDialog] for a page laid out against the whole window, which
/// keeps it out of [FoldPopupArea]'s lower half on iOS.
Future<T?> showFullWindowDialog<T extends Object?>({
  required BuildContext context,
  required RoutePageBuilder pageBuilder,
  bool barrierDismissible = false,
  String? barrierLabel,
  Color barrierColor = const Color(0x80000000),
  Duration transitionDuration = const Duration(milliseconds: 200),
  RouteTransitionsBuilder? transitionBuilder,
  bool useRootNavigator = true,
}) {
  return Navigator.of(context, rootNavigator: useRootNavigator).push<T>(
    _FullWindowDialogRoute<T>(
      fullPageBuilder: pageBuilder,
      barrierDismissible: barrierDismissible,
      barrierLabel: barrierLabel,
      barrierColor: barrierColor,
      transitionDuration: transitionDuration,
      transitionBuilder: transitionBuilder,
    ),
  );
}

class _FullWindowDialogRoute<T> extends RawDialogRoute<T> {
  _FullWindowDialogRoute({
    required this.fullPageBuilder,
    super.barrierDismissible,
    super.barrierLabel,
    super.barrierColor,
    super.transitionDuration,
    super.transitionBuilder,
  }) : super(pageBuilder: fullPageBuilder);

  final RoutePageBuilder fullPageBuilder;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    if (!PlatformDetection.isIOS) {
      return super.buildPage(context, animation, secondaryAnimation);
    }
    return Semantics(
      scopesRoute: true,
      explicitChildNodes: true,
      child: fullPageBuilder(context, animation, secondaryAnimation),
    );
  }
}
