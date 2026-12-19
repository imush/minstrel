import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show BoxHitTestResult, RenderMetaData;

/// Only the handle starts a reorder. Taps and long presses elsewhere stay with the row.
Widget reorderHandle(int index, {Key? key, required String label}) => ReorderableDragStartListener(
  key: key,
  index: index,
  child: Padding(padding: const EdgeInsets.all(12), child: Icon(Icons.drag_handle, semanticLabel: label)),
);

/// The list owns the gesture because scrolling can recycle the original row.
class TrackRangeSelection {
  final StateSetter _update;
  final String? Function(int) _idAt;
  final _hold = DelayedMultiDragGestureRecognizer();
  TrackDrag? _drag;

  TrackRangeSelection(this._update, this._idAt);

  bool get active => _drag != null;

  void toggle(Set<String> selected, String id) {
    if (!active) _update(() => _set(selected, id, !selected.contains(id)));
  }

  Widget listen(BuildContext context, int index, Set<String> selected, {required bool enabled, required Widget child}) =>
      Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: !enabled || active ? null : (event) {
          final id = _idAt(index);
          if (id == null) return;
          _hold.onStart = (position) {
            if (!context.mounted || active || _idAt(index) != id) return null;
            final before = {...selected};
            final add = !before.contains(id);
            var last = index;
            _drag = TrackDrag(Scrollable.of(context), position, (row) {
              if (row == null || row == last) return;
              // Only visit the crossed rows. Retracing restores the old checks.
              final step = row > last ? 1 : -1;
              _update(() {
                while (last != row) {
                  final extending = (last - index) * step >= 0;
                  final key = _idAt(extending ? last + step : last);
                  if (key != null) _set(selected, key, extending ? add : before.contains(key));
                  last += step;
                }
              });
            }, (accept) {
              _update(() {
                _drag = null;
                if (!accept) {
                  selected
                    ..clear()
                    ..addAll(before);
                }
              });
            }, followGaps: true);
            _update(() => _set(selected, id, add));
            return _drag;
          };
          _hold.addPointer(event);
        },
        child: child,
      );

  static void _set(Set<String> selected, String id, bool checked) {
    if (checked) {
      selected.add(id);
    } else {
      selected.remove(id);
    }
  }

  void dispose() {
    _drag?.stop();
    _hold.dispose();
  }
}

/// Follow the row under the finger, even if its height changes or the list scrolls.
class TrackDrag extends Drag {
  static Widget row(int index, {Key? key, required Widget child}) => MetaData(
    key: key,
    metaData: (playlistIndex: index,),
    behavior: HitTestBehavior.opaque,
    child: child,
  );

  final ValueChanged<int?> onRow;
  final ValueChanged<bool> onFinish;
  final bool followGaps;
  final RenderBox _viewport;
  Offset _pointer;
  EdgeDraggingAutoScroller? _scroller;

  TrackDrag(ScrollableState scrollable, this._pointer, this.onRow, this.onFinish, {this.followGaps = false})
      : _viewport = scrollable.context.findRenderObject()! as RenderBox {
    _scroller = EdgeDraggingAutoScroller(scrollable, velocityScalar: 50, onScrollViewScrolled: _updateRow);
  }

  @override
  void update(DragUpdateDetails details) {
    _pointer += details.delta;
    _updateRow(details.delta.dy);
  }

  int? _rowAt(double y) {
    final hit = BoxHitTestResult();
    _viewport.hitTest(hit, position: Offset(_viewport.size.width / 2, y));
    for (final entry in hit.path) {
      if (entry.target case RenderMetaData(metaData: (playlistIndex: int index))) return index;
    }
    return null;
  }

  void _updateRow([double dy = 0]) {
    final scroller = _scroller;
    if (scroller == null || !_viewport.attached || _viewport.size.isEmpty) return;
    final size = _viewport.size;
    final y = _viewport.globalToLocal(_pointer).dy.clamp(0.0, size.height - 1);
    var row = _rowAt(y);
    // A fast sweep can land in the header or empty space beyond the last
    // track. Look back along this movement for the last crossed row.
    if (followGaps && row == null) {
      for (double d = kMinInteractiveDimension / 2; d < dy.abs(); d += kMinInteractiveDimension / 2) {
        final probe = y - d * dy.sign;
        if (probe < 0 || probe >= size.height) break;
        row = _rowAt(probe);
        if (row != null) break;
      }
    }
    onRow(row);
    scroller.startAutoScrollIfNecessary(
      Rect.fromCenter(center: _pointer, width: 1, height: size.height.clamp(0.0, 48.0)),
    );
  }

  void stop() {
    _scroller?.stopAutoScroll();
    _scroller = null;
  }

  @override
  void end(DragEndDetails details) {
    stop();
    onFinish(true);
  }

  @override
  void cancel() {
    stop();
    onFinish(false);
  }
}
