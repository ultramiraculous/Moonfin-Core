import 'dart:async';

import 'package:flutter/widgets.dart';

/// Shows [child] only once it has stayed mounted for [delay], then fades it in.
class DelayedReveal extends StatefulWidget {
  const DelayedReveal({
    super.key,
    required this.delay,
    required this.child,
    this.fadeDuration = const Duration(milliseconds: 200),
  });

  final Duration delay;
  final Duration fadeDuration;
  final Widget child;

  @override
  State<DelayedReveal> createState() => _DelayedRevealState();
}

class _DelayedRevealState extends State<DelayedReveal> {
  Timer? _timer;
  late bool _revealed = widget.delay <= Duration.zero;

  @override
  void initState() {
    super.initState();
    if (!_revealed) {
      _timer = Timer(widget.delay, () {
        if (mounted) setState(() => _revealed = true);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_revealed) return const SizedBox.shrink();
    if (widget.fadeDuration <= Duration.zero) return widget.child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: widget.fadeDuration,
      child: widget.child,
      builder: (context, opacity, child) =>
          Opacity(opacity: opacity, child: child),
    );
  }
}
