import 'package:flutter/material.dart';

import '../../../../util/device_hinge.dart';
import '../../../widgets/bottom_nav/bottom_navbar.dart';
import '../detail_layout_metrics.dart';
import '../detail_hold.dart';

/// Arranges the Modern detail pieces for portrait phones and tablets: a
/// full-bleed backdrop fading into the content, then a vertical stack of hero,
/// Up Next, tabs and the active tab content. Pure arrangement, with all of the
/// pieces built by the host, which leaves [tabBar] out when there are no tabs.
///
/// Half open like a laptop, the backdrop fills the screen above the fold and
/// the rest scrolls below it.
class ModernPortraitLayout extends StatelessWidget {
  final Widget backdrop;
  final Widget hero;
  final Widget? upNext;
  final Widget? tabBar;
  final Widget tabContent;
  final double topInset;
  final ScrollController? scrollController;

  const ModernPortraitLayout({
    super.key,
    required this.backdrop,
    required this.hero,
    required this.tabBar,
    required this.tabContent,
    required this.topInset,
    this.upNext,
    this.scrollController,
  });

  @override
  Widget build(BuildContext context) {
    if (DeviceHinge.isLaptopPosture(context)) {
      return DeviceHinge.splitAtFold(
        context,
        topOffset: 0,
        upper: backdrop,
        lower: DetailHold(
          child: SafeArea(
            top: false,
            bottom: false,
            child: _scrollingContent(context, topGap: 0),
          ),
        ),
      );
    }
    final size = MediaQuery.sizeOf(context);
    return Stack(
      fit: StackFit.expand,
      children: [
        backdrop,
        DetailHold(
          child: SafeArea(
            bottom: false,
            child: _scrollingContent(
              context,
              topGap: detailPortraitBackdropGap(size, topInset),
            ),
          ),
        ),
      ],
    );
  }

  Widget _scrollingContent(BuildContext context, {required double topGap}) {
    return SingleChildScrollView(
      controller: scrollController,
      padding: EdgeInsets.only(bottom: bottomContentInset(context)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(height: topGap),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: hero,
          ),
          if (upNext != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
              child: upNext!,
            ),
          const SizedBox(height: 24),
          if (tabBar != null) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: tabBar,
            ),
            const SizedBox(height: 12),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: tabContent,
          ),
        ],
      ),
    );
  }
}
