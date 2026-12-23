import 'dart:async';

import 'package:flutter/material.dart';
import 'package:minstrel_core/minstrel_core.dart';

/// The letter shown while dragging: the first letter or digit, without
/// accents, or `#` for anything else.
String fastScrollLetter(String title) => String.fromCharCode(fastScrollKey(title).runes.first);

/// The complete key also lets CarPlay split a large letter by its next letters.
String fastScrollKey(String title) {
  final folded = foldForSearch(title.trim());
  var start = 0;
  for (final r in folded.runes) {
    final c = String.fromCharCode(r);
    if (c.trim().isEmpty || '"\'([{¿¡.'.contains(c)) {
      start += c.length;
      continue;
    }
    final key = folded.substring(start).toUpperCase();
    // Any letter, cased or not (Hebrew, Arabic, Hangul, Han), starts its
    // own key; # is for digits and symbols.
    return RegExp(r'\p{L}', unicode: true).hasMatch(c) ? key : '#$key';
  }
  return '#';
}

/// A thumb on the right of a long list that can be dragged to move through
/// it quickly, with a bubble showing where the drag is.
///
/// The list itself must use the nearest [PrimaryScrollController]. Rows are
/// taken to be of similar height, so a fraction of the scroll extent is the
/// same fraction of [itemCount].
class FastScroll extends StatefulWidget {
  final Widget child;

  /// Whether the thumb is offered at all, typically only for long lists.
  final bool enabled;

  final int itemCount;

  /// The label for the row at [index], usually [fastScrollLetter].
  final String Function(int index) labelAt;

  /// Called once per drag, to load rows not yet fetched.
  final VoidCallback? onDragStart;

  const FastScroll({
    super.key,
    required this.child,
    required this.enabled,
    required this.itemCount,
    required this.labelAt,
    this.onDragStart,
  });

  @override
  State<FastScroll> createState() => _FastScrollState();
}

class _FastScrollState extends State<FastScroll> {
  static const _thumbHeight = 48.0;
  static const _touchWidth = 40.0;

  bool _visible = false;
  bool _dragging = false;
  Timer? _hide;
  double _fraction = 0;

  ScrollController? get _controller => PrimaryScrollController.maybeOf(context);

  @override
  void dispose() {
    _hide?.cancel();
    super.dispose();
  }

  bool _onScroll(ScrollNotification n) {
    if (!widget.enabled || n.depth != 0 || n.metrics.axis != Axis.vertical) return false;
    final max = n.metrics.maxScrollExtent;
    if (max <= 0) return false;
    if (!_dragging) {
      setState(() {
        _visible = true;
        _fraction = (n.metrics.pixels / max).clamp(0.0, 1.0);
      });
      _hideSoon();
    }
    return false;
  }

  void _hideSoon() {
    _hide?.cancel();
    _hide = Timer(const Duration(milliseconds: 1500), () {
      if (mounted && !_dragging) setState(() => _visible = false);
    });
  }

  void _dragTo(double dy, double height) {
    final track = height - _thumbHeight;
    if (track <= 0) return;
    final fraction = ((dy - _thumbHeight / 2) / track).clamp(0.0, 1.0);
    setState(() => _fraction = fraction);
    final controller = _controller;
    if (controller == null || !controller.hasClients) return;
    final position = controller.position;
    position.jumpTo(fraction * position.maxScrollExtent);
  }

  @override
  Widget build(BuildContext context) {
    final list = NotificationListener<ScrollNotification>(onNotification: _onScroll, child: widget.child);
    if (!widget.enabled || widget.itemCount == 0) return list;
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight;
        final top = _fraction * (height - _thumbHeight);
        final index = (_fraction * (widget.itemCount - 1)).round();
        return Stack(
          children: [
            list,
            Positioned(
              right: 0,
              top: top,
              width: _touchWidth,
              height: _thumbHeight,
              child: IgnorePointer(
                ignoring: !_visible,
                child: AnimatedOpacity(
                  opacity: _visible ? 1 : 0,
                  duration: const Duration(milliseconds: 200),
                  child: GestureDetector(
                    key: const ValueKey('fast-scroll-thumb'),
                    behavior: HitTestBehavior.opaque,
                    onVerticalDragStart: (d) {
                      _hide?.cancel();
                      setState(() => _dragging = true);
                      widget.onDragStart?.call();
                    },
                    onVerticalDragUpdate: (d) {
                      final box = context.findRenderObject() as RenderBox?;
                      if (box == null) return;
                      _dragTo(box.globalToLocal(d.globalPosition).dy, height);
                    },
                    onVerticalDragEnd: (_) {
                      setState(() => _dragging = false);
                      _hideSoon();
                    },
                    onVerticalDragCancel: () {
                      setState(() => _dragging = false);
                      _hideSoon();
                    },
                    child: Semantics(
                      label: 'Fast scroll',
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 120),
                          width: _dragging ? 10 : 6,
                          height: _thumbHeight,
                          margin: const EdgeInsets.only(right: 2),
                          decoration: BoxDecoration(
                            color: _dragging ? scheme.primary : scheme.outline,
                            borderRadius: BorderRadius.circular(5),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (_dragging)
              Positioned(
                right: _touchWidth + 8,
                top: (top + _thumbHeight / 2 - 36).clamp(0.0, height - 72),
                child: IgnorePointer(
                  child: Container(
                    key: const ValueKey('fast-scroll-bubble'),
                    width: 72,
                    height: 72,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: const BorderRadius.only(
                        topLeft: Radius.circular(36),
                        topRight: Radius.circular(36),
                        bottomLeft: Radius.circular(36),
                      ),
                    ),
                    child: Text(
                      widget.labelAt(index),
                      style: Theme.of(context).textTheme.headlineMedium?.copyWith(color: scheme.onPrimaryContainer),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
