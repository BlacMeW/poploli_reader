import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// Reports quick horizontal swipes by finger, or by two fingers on a trackpad.
///
/// Listens to raw pointers instead of using a drag recognizer: the selectable
/// book text covers most of the page and would win the gesture. Slow drags
/// are left alone, since they select text after a long press.
class PageSwipeDetector extends StatefulWidget {
  const PageSwipeDetector({
    super.key,
    required this.onSwipe,
    required this.child,
  });

  /// Called with true for the next page (content pushed to the left).
  final ValueChanged<bool> onSwipe;
  final Widget child;

  @override
  State<PageSwipeDetector> createState() => _PageSwipeDetectorState();
}

class _PageSwipeDetectorState extends State<PageSwipeDetector> {
  static const _minDistance = 60.0;
  static const _maxDuration = Duration(milliseconds: 500);

  final _pointers = <int>{};
  // Null when the touch cannot be a swipe (a second finger came down).
  Offset? _start;
  Duration _startTime = Duration.zero;
  Offset _pan = Offset.zero;

  void _down(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.touch &&
        event.kind != PointerDeviceKind.stylus) {
      return;
    }
    _pointers.add(event.pointer);
    _start = _pointers.length == 1 ? event.position : null;
    _startTime = event.timeStamp;
  }

  void _up(PointerUpEvent event) {
    if (!_pointers.remove(event.pointer)) return;
    final start = _start;
    _start = null;
    if (start != null) _finish(event.position - start, event.timeStamp);
  }

  void _finish(Offset moved, Duration time) {
    if (time - _startTime > _maxDuration) return;
    if (moved.dx.abs() < _minDistance) return;
    // Mostly vertical movement scrolls the page.
    if (moved.dx.abs() < 2 * moved.dy.abs()) return;
    widget.onSwipe(moved.dx < 0);
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: _down,
    onPointerUp: _up,
    onPointerCancel: (event) {
      _pointers.remove(event.pointer);
      _start = null;
    },
    onPointerPanZoomStart: (event) {
      _pan = Offset.zero;
      _startTime = event.timeStamp;
    },
    onPointerPanZoomUpdate: (event) => _pan = event.pan,
    onPointerPanZoomEnd: (event) => _finish(_pan, event.timeStamp),
    child: widget.child,
  );
}
