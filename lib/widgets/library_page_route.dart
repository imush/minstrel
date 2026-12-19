import 'package:flutter/material.dart';

/// Keep the page underneath stationary while the new page slides over it.
/// The foreground page still handles the platform's back gesture.
class LibraryPageRoute<T> extends MaterialPageRoute<T> {
  LibraryPageRoute({required super.builder, this.restoreScroll});

  final bool Function({required bool beforeLayout})? restoreScroll;

  @override
  bool canTransitionFrom(TransitionRoute<dynamic> previousRoute) => false;

  final _foreground = ProxyAnimation();
  late final _viewport = _ViewportObserver(_prepareList);
  bool _covered = false;

  @override
  void install() {
    super.install();
    WidgetsBinding.instance.addObserver(_viewport);
    _foreground.parent = animation;
    controller!.addStatusListener(_onStatus);
  }

  void _prepareList() {
    if (!isCurrent || !_covered || !overlayEntries.first.opaque) return;
    // Let Flutter lay out the list at the new size while this page still
    // covers it completely. Do this at resize time, before Back is pressed.
    overlayEntries.first.opaque = false;
    _finishLayout();
  }

  void _onStatus(AnimationStatus status) {
    final wasCovered = _covered;
    _covered = status == AnimationStatus.completed;
    if (_covered) _foreground.parent = animation; // A cancelled back swipe.
    if (!wasCovered || !status.isAnimating) return;

    // Let Navigator lay out the previous page at its restored offset behind
    // this page, even if a back swipe has already moved in the first frame.
    _foreground.parent = kAlwaysCompleteAnimation;
    restoreScroll?.call(beforeLayout: true);
    _finishLayout();
  }

  void _finishLayout() {
    final resizing = _covered;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (navigator == null || resizing != _covered) return;
      // A lazy list can revise its estimated extent as the last rows build.
      // Paint a corrected offset under cover before releasing the page.
      if (restoreScroll?.call(beforeLayout: false) == true) {
        _finishLayout();
      } else if (resizing) {
        overlayEntries.first.opaque = true;
      } else {
        _foreground.parent = animation;
      }
    });
  }

  @override
  Widget buildTransitions(BuildContext context, Animation<double> animation,
      Animation<double> secondaryAnimation, Widget child) =>
      super.buildTransitions(context, _foreground, secondaryAnimation, child);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(_viewport);
    controller!.removeStatusListener(_onStatus);
    super.dispose();
  }
}

// Keep the binding's back-gesture callbacks separate from the route's.
class _ViewportObserver with WidgetsBindingObserver {
  _ViewportObserver(this.onResize);
  final VoidCallback onResize;

  @override
  void didChangeMetrics() => onResize();
}
