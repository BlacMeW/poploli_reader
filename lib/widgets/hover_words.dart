import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:provider/provider.dart';

import '../state/app_state.dart';

/// Shows what a word of the original text means when the mouse rests on it.
/// [child] is the [SelectableText] that renders [text].
class HoverWords extends StatefulWidget {
  final String text;
  final Widget child;

  const HoverWords({super.key, required this.text, required this.child});

  @override
  State<HoverWords> createState() => _HoverWordsState();
}

class _HoverWordsState extends State<HoverWords> {
  /// Letters, with apostrophes or hyphens inside ("don't", "well-known").
  static final _word = RegExp(
    r"[\p{L}\p{M}]+(?:['’\-][\p{L}\p{M}]+)*",
    unicode: true,
  );

  /// Long enough that moving across a line asks for nothing.
  static const _rest = Duration(milliseconds: 450);
  static const _popupWidth = 280.0;

  final _popup = OverlayPortalController();
  Timer? _timer;
  TextRange? _range;
  Offset _at = Offset.zero;
  Future<String>? _meaning;

  @override
  void didUpdateWidget(HoverWords old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) _hide();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _hide() {
    _timer?.cancel();
    _range = null;
    if (!_popup.isShowing) return;
    // Not during a build (didUpdateWidget).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _range == null && _popup.isShowing) _popup.hide();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  static RenderEditable? _editable(RenderObject? node) {
    if (node == null || node is RenderEditable) return node as RenderEditable?;
    RenderEditable? found;
    node.visitChildren((child) => found ??= _editable(child));
    return found;
  }

  /// The word under [position] (global), if the pointer is really on it.
  TextRange? _wordAt(Offset position) {
    final editable = _editable(context.findRenderObject());
    if (editable == null) return null;
    final offset = editable.getPositionForPoint(position).offset;
    for (final match in _word.allMatches(widget.text)) {
      if (match.start > offset) break;
      if (match.end < offset) continue;
      final local = editable.globalToLocal(position);
      final onIt = editable
          .getBoxesForSelection(
            TextSelection(baseOffset: match.start, extentOffset: match.end),
          )
          .any((box) => box.toRect().inflate(2).contains(local));
      return onIt ? TextRange(start: match.start, end: match.end) : null;
    }
    return null;
  }

  void _onHover(Offset position) {
    final range = _wordAt(position);
    if (range == _range) return;
    _hide();
    if (range == null) return;
    _range = range;
    _at = position;
    _timer = Timer(_rest, () {
      final meaning = context.read<AppState>().lookupWord(
        range.textInside(widget.text),
        widget.text,
      );
      if (meaning == null) return;
      setState(() {
        _meaning = meaning;
      });
      _popup.show();
    });
  }

  Widget _buildPopup(BuildContext context) {
    final range = _range;
    if (range == null || !range.isValid) return const SizedBox.shrink();
    final overlay =
        Overlay.of(this.context).context.findRenderObject()! as RenderBox;
    final at = overlay.globalToLocal(_at);
    final size = overlay.size;
    final below = at.dy < size.height * 0.7;
    final scheme = Theme.of(context).colorScheme;
    return Positioned(
      left: (at.dx - 40).clamp(8.0, size.width - _popupWidth - 8),
      top: below ? at.dy + 20 : null,
      bottom: below ? null : size.height - at.dy + 14,
      width: _popupWidth,
      // Never takes the hover away from the word below it.
      child: IgnorePointer(
        child: Align(
          alignment: Alignment.topLeft,
          heightFactor: 1,
          child: Material(
            elevation: 6,
            color: scheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: FutureBuilder<String>(
                future: _meaning,
                builder: (context, snapshot) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      range.textInside(widget.text),
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: scheme.primary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      snapshot.connectionState != ConnectionState.done
                          ? '…'
                          : snapshot.data ?? 'Could not look this word up.',
                      style: TextStyle(color: scheme.onSurface, height: 1.5),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return OverlayPortal(
      controller: _popup,
      overlayChildBuilder: _buildPopup,
      child: MouseRegion(
        onHover: (event) => _onHover(event.position),
        onExit: (_) => _hide(),
        child: widget.child,
      ),
    );
  }
}
