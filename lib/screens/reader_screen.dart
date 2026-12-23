import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show KeyEvent, KeyDownEvent, KeyRepeatEvent, LogicalKeyboardKey;
import 'package:provider/provider.dart';

import '../app.dart';
import '../models/models.dart';
import '../services/llm_client.dart';
import '../state/app_state.dart';
import 'settings_screen.dart';

/// Warm sepia paper palette for the reading theme. Seed drives derived
/// colors (primary, containers); onSurface is overridden for a softer,
/// non-glaring reading contrast than pure black-on-cream.
ThemeData _sepiaReaderTheme(ThemeData base) {
  const seed = Color(0xFF8A6F4E);
  const paper = Color(0xFFF4ECD8);
  final scheme = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: Brightness.light,
  ).copyWith(surface: paper, onSurface: const Color(0xFF5B4636));
  return base.copyWith(
    colorScheme: scheme,
    scaffoldBackgroundColor: paper,
    appBarTheme: base.appBarTheme.copyWith(backgroundColor: paper),
  );
}

/// Light reading variant: reuse the app seed but on the light scheme and
/// the light scaffold color defined in AppColors.
ThemeData _lightReaderTheme(ThemeData base) {
  final scheme = ColorScheme.fromSeed(
    seedColor: AppColors.seed,
    brightness: Brightness.light,
  );
  return base.copyWith(
    colorScheme: scheme,
    scaffoldBackgroundColor: AppColors.lightScaffold,
    appBarTheme: base.appBarTheme.copyWith(
      backgroundColor: AppColors.lightScaffold,
    ),
  );
}

/// Resolve the reader-local theme for [mode]: 'light' | 'dark' | 'sepia'.
/// 'dark' returns the ambient theme untouched, preserving the current look.
ThemeData _readThemeOf(BuildContext context, String mode) {
  final base = Theme.of(context);
  switch (mode) {
    case 'light':
      return _lightReaderTheme(base);
    case 'sepia':
      return _sepiaReaderTheme(base);
    default:
      return base;
  }
}

/// The reading screen: shows one chapter of the current book with
/// tap-to-translate paragraphs, a table of contents and reader controls.
class ReaderScreen extends StatefulWidget {
  final Book book;

  const ReaderScreen({super.key, required this.book});

  @override
  State<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends State<ReaderScreen> {
  final ScrollController _scrollController = ScrollController();
  // A ScrollController can only be attached to one scrollable, so the
  // right column of a two-page spread gets its own controller.
  final ScrollController _rightScrollController = ScrollController();

  // True once the initial openBook() has produced a parsed book so we can
  // restore cached translations for chapter 0.
  bool _initialLoadDone = false;
  int _lastChapterIndex = -1;

  // Scroll position within the current chapter, 0..1, used for the
  // overall reading-progress bar under the app bar.
  double _scrollFraction = 0.0;

  // Paginated reading: the current chapter is chunked into pages of
  // paragraph indices (absolute ids, so translation keys still work).
  int _pageIndex = 0;
  List<List<int>> _chapterPages = [];

  // Signature of the settings that affect pagination. When it changes we
  // reset scroll to the top of the (possibly new) page so the change is
  // immediately visible.
  String _lastChunkKey = '';

  // Reading position per book (book id → [chapterIndex, pageIndex, scroll
  // fraction]). Static so it survives widget-state recreation on book
  // switch; used to restore the last read page after transient rebuilds
  // (e.g. translation-error flag reloads).
  static final Map<String, List<double>> _bookPositions = {};
  bool _restoredPosition = false;

  @override
  void initState() {
    super.initState();
    final state = context.read<AppState>();
    if (state.currentBook?.id != widget.book.id) {
      state.openBook(widget.book);
    }
    _ensureChapterTranslations();
    _rebuildChapterPages();
    _scrollController.addListener(_onScroll);
    // Watch for async parsing completion and chapter changes.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _ensureChapterTranslations();
      _maybeRestorePosition();
    });
  }

  /// Heuristic: how many paragraphs fit on a single page at the current
  /// font size, line height and margins. Roughly continuous: bigger
  /// font/line-height ⇒ fewer paragraphs per page. Every settings change
  /// must shift pagination, otherwise users perceive sliders as broken.
  int _paragraphsPerPage() {
    final s = context.read<AppState>();
    // Estimate how many paragraphs fit vertically; a "paragraph unit"
    // is ~1.4 display lines. Line box height grows with font & spacing.
    final per = (600 / (s.fontSize * s.lineHeight * 1.4)).floor();
    return per.clamp(2, 10);
  }

  void _rebuildChapterPages() {
    final parsed = context.read<AppState>().parsedBook;
    if (parsed == null) {
      _chapterPages = [];
      return;
    }
    final index = context.read<AppState>().currentChapterIndex;
    if (index < 0 || index >= parsed.chapters.length) {
      _chapterPages = [];
      return;
    }
    // Flagged-only mode: paginate over the filtered paragraph list, but
    // keep the ORIGINAL chapter indices so paragraph ids ('p-$i') and
    // cached translations stay aligned.
    final s = context.read<AppState>();
    final indices = <int>[
      for (int i = 0; i < parsed.chapters[index].paragraphs.length; i++)
        if (!s.flaggedOnly || s.flaggedParagraphs.contains('p-$i')) i,
    ];
    final per = _paragraphsPerPage();
    // In double-page mode a unit is a spread holding TWO pages, so each
    // page keeps the same content density as a single-mode page and the
    // spread visibly reads like two physical book pages side by side.
    final chunk = s.pageView == 'double' ? per * 2 : per;
    final pages = <List<int>>[];
    // Advance by the full chunk so consecutive pages NEVER overlap.
    // (Advancing by `per` while filling `per * 2` caused the left and
    // right columns of a spread to duplicate paragraphs.)
    for (int i = 0; i < indices.length; i += chunk) {
      final end = (i + chunk).clamp(0, indices.length);
      pages.add(indices.sublist(i, end));
    }
    _chapterPages = pages;
    // Re-chunking (e.g. after a font-size change shrinks the page count)
    // can leave [_pageIndex] out of range; clamp it so keyboard nav and
    // the progress bar stay consistent.
    if (_chapterPages.isEmpty) {
      _pageIndex = 0;
    } else {
      _pageIndex = _pageIndex.clamp(0, _chapterPages.length - 1);
    }
  }

  /// Number of navigable units in the current chapter: one per page in
  /// single mode, one per two-page spread in double mode. [_pageIndex]
  /// addresses this unit (spread index when in double mode).
  int _unitCount() {
    final pages = _chapterPages.length;
    if (pages == 0) return 0;
    if (context.read<AppState>().pageView == 'double') {
      return (pages + 1) ~/ 2;
    }
    return pages;
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final max = position.maxScrollExtent;
    final fraction = max <= 0 ? 0.0 : position.pixels / max;
    // Throttle: rebuilding the whole chapter list on every pixel is wasteful.
    if ((fraction - _scrollFraction).abs() > 0.005) {
      _scrollFraction = fraction;
      _savePosition();
      setState(() {});
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _rightScrollController.dispose();
    super.dispose();
  }

  void _ensureChapterTranslations() {
    if (!mounted) return;
    final state = context.read<AppState>();
    final parsed = state.parsedBook;
    final index = state.currentChapterIndex;
    if (parsed == null || state.parsing) return;
    if (!_initialLoadDone) {
      _initialLoadDone = true;
      state.loadChapterTranslations(parsed, index);
    } else if (index != _lastChapterIndex) {
      state.loadChapterTranslations(parsed, index);
    }
    _lastChapterIndex = index;
  }

  /// Remembers where the reader is (chapter, page, scroll fraction) so the
  /// exact spot can be restored after transient rebuilds (flag reloads,
  /// translation errors) or when coming back to the book.
  void _savePosition() {
    final state = context.read<AppState>();
    final index = state.currentChapterIndex.clamp(0, 1 << 30).toDouble();
    _bookPositions[widget.book.id] = [
      index,
      _pageIndex.clamp(0, 1 << 30).toDouble(),
      _scrollFraction.clamp(0.0, 1.0),
    ];
  }

  /// Restores the saved reading position once the book is parsed. No-op on
  /// first open (nothing saved yet) or while parsing is still in progress —
  /// in the latter case the restore is retried on the next rebuild.
  void _maybeRestorePosition() {
    if (!mounted || _restoredPosition) return;
    final state = context.read<AppState>();
    if (state.parsing || state.parsedBook == null) return;
    _restoredPosition = true;
    final saved = _bookPositions[widget.book.id];
    if (saved == null) return;
    final chapter = saved[0].round().clamp(
      0,
      state.parsedBook!.chapters.length - 1,
    );
    final page = saved[1].round();
    final fraction = saved[2];
    setState(() {
      if (chapter != state.currentChapterIndex) {
        state.goToChapter(chapter);
        _ensureChapterTranslations();
      }
      _pageIndex = page;
      _rebuildChapterPages();
      _scrollFraction = fraction;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final position = _scrollController.position;
      if (position.hasContentDimensions) {
        _scrollController.jumpTo(
          position.maxScrollExtent * _scrollFraction,
        );
      }
    });
  }

  void _scrollToTop() {
    setState(() => _scrollFraction = 0.0);
    for (final controller in [_scrollController, _rightScrollController]) {
      if (controller.hasClients) {
        controller.jumpTo(0);
      }
    }
  }

  void _goToChapter(int index) {
    final state = context.read<AppState>();
    state.goToChapter(index);
    _ensureChapterTranslations();
    setState(() {
      _pageIndex = 0;
      _rebuildChapterPages();
    });
    _scrollToTop();
  }

  /// Handles chapter-level keyboard shortcuts. Returns true when the key was
  /// consumed so the [Focus] wrapper can stop propagation.
  bool _handleChapterKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    final pressed = event.logicalKey;
    bool isNext =
        pressed == LogicalKeyboardKey.arrowRight ||
        pressed == LogicalKeyboardKey.arrowDown ||
        pressed == LogicalKeyboardKey.space ||
        pressed == LogicalKeyboardKey.pageDown;
    bool isPrev =
        pressed == LogicalKeyboardKey.arrowLeft ||
        pressed == LogicalKeyboardKey.arrowUp ||
        pressed == LogicalKeyboardKey.pageUp;
    if (!isNext && !isPrev) return false;

    final state = context.read<AppState>();
    final parsed = state.parsedBook;
    if (parsed == null || parsed.chapters.isEmpty) return true;
    final index = state.currentChapterIndex;

    // Paginated mode: move within the chapter first; at the chapter
    // boundary fall through to chapter navigation. [_pageIndex] counts
    // pages (single) or spreads (double), matching [_unitCount].
    final units = _unitCount();
    if (units > 1) {
      if (isNext && _pageIndex < units - 1) {
        setState(() => _pageIndex++);
        _scrollToTop();
        return true;
      }
      if (isPrev && _pageIndex > 0) {
        setState(() => _pageIndex--);
        _scrollToTop();
        return true;
      }
    }

    if (isNext && index < parsed.chapters.length - 1) {
      _goToChapter(index + 1);
    } else if (isPrev && index > 0) {
      _goToChapter(index - 1);
    }
    return true;
  }

  // --------------------------------------------------------------- actions ---

  Future<void> _translateParagraph(String id, String text) async {
    final state = context.read<AppState>();
    if (!state.aiConfigured) {
      _promptConfigureAi();
      return;
    }
    if (state.chapterTranslations.containsKey(id) ||
        state.loadingParagraphs.contains(id)) {
      return;
    }
    try {
      await state.translateParagraph(id, text);
    } on LlmException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      // Error is surfaced inline via state.errorFor(id).
    }
  }

  Future<void> _translateChapter() async {
    final state = context.read<AppState>();
    final parsed = state.parsedBook;
    if (parsed == null) return;
    if (!state.aiConfigured) {
      _promptConfigureAi();
      return;
    }
    final index = state.currentChapterIndex;
    final chapter = parsed.chapters[index];
    final ids = List.generate(chapter.paragraphCount, (i) => 'p-$i');
    final texts = {
      for (var i = 0; i < chapter.paragraphs.length; i++)
        'p-$i': chapter.paragraphs[i],
    };
    try {
      await state.translateChapter(parsed, index, ids, texts);
      if (!mounted) return;
      final failed = state.failedParagraphCount;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            failed > 0
                ? 'Translation finished with $failed failed paragraph${failed == 1 ? '' : 's'} — tap a paragraph to retry'
                : 'Chapter translated',
          ),
        ),
      );
    } on LlmException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e')),
        );
      }
    }
  }

  Future<void> _askAi(String passage) async {
    final state = context.read<AppState>();
    if (!state.aiConfigured) {
      _promptConfigureAi();
      return;
    }
    final controller = TextEditingController();
    String? answer;
    String? error;
    var asking = false;

    Future<void> ask(StateSetter setDialogState) async {
      final question = controller.text.trim();
      if (question.isEmpty) return;
      setDialogState(() {
        asking = true;
        answer = null;
        error = null;
      });
      try {
        final result = await context.read<AppState>().llm.askAboutPassage(
          config: context.read<AppState>().llmConfig,
          passage: passage,
          question: question,
        );
        setDialogState(() {
          asking = false;
          answer = result;
        });
      } on LlmException catch (e) {
        setDialogState(() {
          asking = false;
          error = e.message;
        });
      } catch (e) {
        setDialogState(() {
          asking = false;
          error = e.toString();
        });
      }
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final colors = dialogContext.colors;
          final texts = dialogContext.texts;
          return AlertDialog(
            title: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: colors.primary.withValues(alpha: 0.15),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.auto_awesome_rounded,
                    size: 18,
                    color: colors.primary,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Ask AI about this passage',
                    style: texts.titleMedium,
                  ),
                ),
              ],
            ),
            content: SizedBox(
              width: 480,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: double.maxFinite,
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                    decoration: BoxDecoration(
                      color: colors.primary.withValues(alpha: 0.08),
                      borderRadius: const BorderRadius.horizontal(
                        right: Radius.circular(8),
                      ),
                      border: Border(
                        left: BorderSide(color: colors.primary, width: 3),
                      ),
                    ),
                    child: Text(
                      passage,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontStyle: FontStyle.italic,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: controller,
                    enabled: !asking,
                    decoration: InputDecoration(
                      hintText: 'e.g. Explain this metaphor',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      isDense: true,
                    ),
                    onSubmitted: (q) =>
                        q.trim().isEmpty ? null : ask(setDialogState),
                  ),
                  if (asking)
                    const Padding(
                      padding: EdgeInsets.only(top: 14),
                      child: Center(
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    ),
                  if (answer != null)
                    Container(
                      width: double.maxFinite,
                      margin: const EdgeInsets.only(top: 14),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: colors.primaryContainer.withValues(alpha: 0.25),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: colors.primary.withValues(alpha: 0.25),
                        ),
                      ),
                      child: SelectableText(
                        answer!,
                        style: const TextStyle(height: 1.4),
                      ),
                    ),
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.error_outline,
                            size: 16,
                            color: colors.error,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              error!,
                              style: TextStyle(
                                color: colors.error,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: asking
                    ? null
                    : () => Navigator.of(dialogContext).pop(),
                child: const Text('Close'),
              ),
              FilledButton.icon(
                onPressed: asking ? null : () => ask(setDialogState),
                icon: const Icon(Icons.send_rounded, size: 16),
                label: const Text('Ask'),
              ),
            ],
          );
        },
      ),
    );

    controller.dispose();
  }

  void _promptConfigureAi() {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('AI provider is not configured yet.'),
        action: SnackBarAction(
          label: 'Settings',
          onPressed: () {
            Navigator.of(
              context,
            ).push(MaterialPageRoute(builder: (_) => const SettingsScreen()));
          },
        ),
      ),
    );
  }

  void _showTableOfContents() {
    final state = context.read<AppState>();
    final parsed = state.parsedBook;
    if (parsed == null) return;
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) {
        final colors = sheetContext.colors;
        final texts = sheetContext.texts;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SheetHandle(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
                  child: Row(
                    children: [
                      Text('Contents', style: texts.titleLarge),
                      const SizedBox(width: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: colors.primaryContainer.withValues(alpha: 0.4),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '${parsed.chapters.length} chapters',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: colors.onPrimaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                const SizedBox(height: 6),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: parsed.chapters.length,
                    itemBuilder: (context, i) {
                      final isCurrent = i == state.currentChapterIndex;
                      return ListTile(
                        selected: isCurrent,
                        selectedTileColor: colors.primaryContainer.withValues(
                          alpha: 0.4,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        leading: Container(
                          width: 34,
                          height: 34,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: isCurrent
                                ? colors.primary
                                : colors.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            '${i + 1}',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: isCurrent
                                  ? colors.onPrimary
                                  : colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                        title: Text(
                          parsed.chapters[i].title,
                          style: TextStyle(
                            fontWeight: isCurrent
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                        subtitle: Text(
                          '${parsed.chapters[i].paragraphCount} paragraphs',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                        onTap: () {
                          Navigator.of(sheetContext).pop();
                          _goToChapter(i);
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showReaderControls() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => const _ReaderControlsSheet(),
    );
  }

  // ------------------------------------------------------------------ build ---

  @override
  Widget build(BuildContext context) {
    return Consumer<AppState>(
      builder: (context, state, _) {
        _ensureChapterTranslations();

        if (state.currentBook?.id != widget.book.id) {
          // Book was switched underneath us; (re)open it.
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => state.openBook(widget.book),
          );
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }

        if (state.parsing ||
            (state.parsedBook == null && state.parseError == null)) {
          final colors = context.colors;
          return Scaffold(
            appBar: AppBar(title: Text(widget.book.title)),
            body: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      color: colors.primary.withValues(alpha: 0.12),
                      shape: BoxShape.circle,
                    ),
                    child: const Padding(
                      padding: EdgeInsets.all(22),
                      child: CircularProgressIndicator(strokeWidth: 3),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Opening…',
                    style: context.texts.labelLarge?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        final error = state.parseError;
        if (error != null) {
          final colors = context.colors;
          return Scaffold(
            appBar: AppBar(title: Text(widget.book.title)),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: colors.errorContainer.withValues(alpha: 0.5),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.error_outline,
                        size: 32,
                        color: colors.onErrorContainer,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Could not open this book',
                      style: context.texts.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 360),
                      child: Text(
                        error,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: colors.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        final parsed = state.parsedBook!;
        final index = state.currentChapterIndex.clamp(
          0,
          parsed.chapters.length - 1,
        );
        final chapter = parsed.chapters[index];
        final fontFamily = state.fontFamily == 'serif'
            ? FontFamily.serif
            : FontFamily.sans;

        // Retry the deferred restore if the first frame ran while parsing
        // was still in progress. Must run before we snapshot positions.
        _maybeRestorePosition();

        // Re-chunk the chapter whenever it (or the page size) changes and
        // clamp the current page so settings changes can't go out of range.
        _rebuildChapterPages();
        _savePosition();
        final unitCount = _unitCount();
        final page = unitCount == 0 ? 0 : _pageIndex.clamp(0, unitCount - 1);

        // If a setting that affects pagination changed, jump to the top of
        // the (new) current page after layout so the effect is visible.
        // "Flagged only" is deliberately excluded: toggling or reloading
        // validation flags reshuffles pages and must NOT yank the reader
        // back to the top.
        final chunkKey =
            '${state.fontSize}:${state.lineHeight}:${state.margins}:${state.pageView}';
        if (chunkKey != _lastChunkKey) {
          final isFirst = _lastChunkKey.isEmpty;
          _lastChunkKey = chunkKey;
          if (!isFirst) {
            WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToTop());
          }
        }
        // Double mode whenever "Two" is selected — no silent downgrade.
        // Narrow windows and single-page chapters used to fall back to a
        // single-column render, which made the layout toggle look broken.
        final bool doubleMode = state.pageView == 'double';

        return Theme(
          data: _readThemeOf(context, state.readTheme),
          child: Focus(
            autofocus: true,
            onKeyEvent: (node, event) => _handleChapterKey(event)
                ? KeyEventResult.handled
                : KeyEventResult.ignored,
            child: Scaffold(
              appBar: AppBar(
                bottom: PreferredSize(
                  // Overall book progress: completed chapters + this
                  // chapter's page position. Hidden at rest (chapter 0,
                  // top of book) to avoid a stray line.
                  preferredSize: const Size.fromHeight(2),
                  child: Builder(
                    builder: (context) {
                      final progress = unitCount > 0
                          ? (index +
                                    ((page + _scrollFraction)
                                            .clamp(0, unitCount)
                                            .toDouble()) /
                                        unitCount) /
                                parsed.chapters.length
                          : (index + _scrollFraction) / parsed.chapters.length;
                      if (progress <= 0.001) return const SizedBox(height: 2);
                      return LinearProgressIndicator(
                        value: progress.clamp(0.0, 1.0),
                        minHeight: 2,
                        backgroundColor: Colors.transparent,
                        valueColor: AlwaysStoppedAnimation(
                          context.colors.primary,
                        ),
                      );
                    },
                  ),
                ),
                title: Text(chapter.title, overflow: TextOverflow.ellipsis),
                actions: [
                  if (state.translating)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  Icons.translate_rounded,
                                  size: 14,
                                  color: context.colors.primary,
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    state.hasChunkProgress
                                        ? 'Chunk ${state.translationChunkIndex}/${state.translationChunkTotal} · '
                                          '${state.translationDoneParagraphs}/${state.translationTotalParagraphs} paragraphs'
                                        : (state.translationProgress ?? 'Translating...'),
                                    style: context.texts.bodySmall,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                GestureDetector(
                                  onTap: state.cancelTranslation,
                                  child: Text(
                                    'Cancel',
                                    style: context.texts.bodySmall?.copyWith(
                                      color: context.colors.error,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            if (state.hasChunkProgress)
                              // Segmented bar: one segment per chunk, each
                              // segment itself shows paragraph progress so the
                              // chapter-splitting is visible at a glance.
                              _ChunkProgressBar(state: state)
                            else
                              LinearProgressIndicator(
                                minHeight: 3,
                              ),
                          ],
                        ),
                      ),
                    )
                  else
                    IconButton(
                      tooltip: 'Auto-translate chapter',
                      icon: const Icon(Icons.translate_rounded),
                      onPressed: _translateChapter,
                    ),
                  IconButton(
                    tooltip: 'Reader settings',
                    icon: const Icon(Icons.text_fields_rounded),
                    onPressed: _showReaderControls,
                  ),
                  IconButton(
                    tooltip: 'Table of contents',
                    icon: const Icon(Icons.list_rounded),
                    onPressed: _showTableOfContents,
                  ),
                ],
              ),
              bottomNavigationBar: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      TextButton.icon(
                        onPressed: index > 0
                            ? () => _goToChapter(index - 1)
                            : null,
                        icon: const Icon(Icons.chevron_left_rounded),
                        label: const Text('Previous'),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: context.colors.surfaceContainerHighest
                              .withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: AppColors.hairline),
                        ),
                        child: Text(
                          unitCount > 1
                              ? '${index + 1} / ${parsed.chapters.length} · p ${page + 1}/$unitCount'
                              : '${index + 1} / ${parsed.chapters.length}',
                          style: context.texts.labelMedium,
                        ),
                      ),
                      TextButton.icon(
                        onPressed: index < parsed.chapters.length - 1
                            ? () => _goToChapter(index + 1)
                            : null,
                        label: const Text('Next'),
                        icon: const Icon(Icons.chevron_right_rounded),
                      ),
                    ],
                  ),
                ),
              ),
              body: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: doubleMode ? 1040 : 720,
                  ),
                  child: Builder(
                    builder: (context) {
                      // Two-page spread whenever double mode is selected.
                      final spread = doubleMode;

                      // The pages addressed by the current unit ([page]):
                      // one page in single/narrow mode, two in a spread.
                      final leftList =
                          _chapterPages[doubleMode ? 2 * page : page];
                      final rightList =
                          doubleMode && 2 * page + 1 < _chapterPages.length
                          ? _chapterPages[2 * page + 1]
                          : const <int>[];
                      final isLastUnit = page == unitCount - 1;

                      Widget paragraphAt(int i) => _ParagraphView(
                        paragraphId: 'p-$i',
                        text: chapter.paragraphs[i],
                        fontSize: state.fontSize,
                        lineHeight: state.lineHeight,
                        fontFamily: fontFamily,
                        onTranslate: _translateParagraph,
                        onAskAi: _askAi,
                        onRetranslate: (id) => state.retranslateParagraph(
                          id,
                          chapter.paragraphs[i],
                        ),
                      );

                      Widget endNav() => _ChapterEndNav(
                        hasNext: index < parsed.chapters.length - 1,
                        hasPrev: index > 0,
                        onNext: () => _goToChapter(index + 1),
                        onPrev: () => _goToChapter(index - 1),
                      );

                      EdgeInsets pagePadding() => EdgeInsets.fromLTRB(
                        state.margins,
                        16,
                        state.margins,
                        24,
                      );

                      // One reading column: a page's paragraphs, with the
                      // chapter-end nav appended after the final unit.
                      Widget pageColumn(
                        List<int> list,
                        bool withEndNav, {
                        ScrollController? controller,
                      }) => ListView.builder(
                        controller: controller ?? _scrollController,
                        padding: pagePadding(),
                        itemCount: list.length + (withEndNav ? 1 : 0),
                        itemBuilder: (context, row) {
                          if (withEndNav && row == list.length) {
                            return endNav();
                          }
                          return paragraphAt(list[row]);
                        },
                      );

                      if (!spread) {
                        // Single mode (or double mode in a narrow window):
                        // show the pages of this unit stacked vertically so
                        // no content is skipped.
                        if (rightList.isEmpty) {
                          return pageColumn(leftList, isLastUnit);
                        }
                        final rows = leftList.length + rightList.length;
                        return ListView.builder(
                          controller: _scrollController,
                          padding: pagePadding(),
                          itemCount: rows + (isLastUnit ? 1 : 0),
                          itemBuilder: (context, row) {
                            if (isLastUnit && row == rows) {
                              return endNav();
                            }
                            final list = row < leftList.length
                                ? leftList
                                : rightList;
                            return paragraphAt(
                              list[row < leftList.length
                                  ? row
                                  : row - leftList.length],
                            );
                          },
                        );
                      }

                      // Two-page spread: each page reads top-to-bottom in
                      // its own column, like a physical book. The columns
                      // share one scroll controller so arrow keys / the
                      // progress fraction stay consistent.
                      return Padding(
                        padding: EdgeInsets.fromLTRB(
                          state.margins,
                          0,
                          state.margins,
                          0,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(child: pageColumn(leftList, false)),
                            const SizedBox(width: 24),
                            Expanded(
                              child: Stack(
                                children: [
                                  Positioned.fill(
                                    child: pageColumn(
                                      rightList,
                                      false,
                                      controller: _rightScrollController,
                                    ),
                                  ),
                                  if (isLastUnit && rightList.isEmpty)
                                    Align(
                                      alignment: Alignment.topCenter,
                                      child: Padding(
                                        padding: const EdgeInsets.only(top: 16),
                                        child: endNav(),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ChapterEndNav extends StatelessWidget {
  final bool hasNext;
  final bool hasPrev;
  final VoidCallback onNext;
  final VoidCallback onPrev;

  const _ChapterEndNav({
    required this.hasNext,
    required this.hasPrev,
    required this.onNext,
    required this.onPrev,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 28),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          OutlinedButton.icon(
            onPressed: hasPrev ? onPrev : null,
            icon: const Icon(Icons.chevron_left_rounded, size: 18),
            label: const Text('Previous chapter'),
          ),
          FilledButton.tonalIcon(
            onPressed: hasNext ? onNext : null,
            label: const Text('Next chapter'),
            icon: const Icon(Icons.chevron_right_rounded, size: 18),
          ),
        ],
      ),
    );
  }
}

/// Segmented progress bar: one segment per translation chunk. Completed
/// chunks are solid, the in-flight chunk animates, pending chunks stay
/// faint — making the chunk-by-chunk split visible while translating.
class _ChunkProgressBar extends StatelessWidget {
  final AppState state;

  const _ChunkProgressBar({required this.state});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final total = state.translationChunkTotal;
    final current = state.translationChunkIndex;
    return SizedBox(
      height: 4,
      child: Row(
        children: [
          for (var i = 0; i < total; i++) ...[
            if (i > 0) const SizedBox(width: 2),
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: _buildSegment(context, scheme, i + 1, current),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSegment(BuildContext context, ColorScheme scheme, int index, int current) {
    if (index < current) {
      return ColoredBox(color: scheme.primary);
    }
    if (index == current) {
      // Intra-chunk progress isn't exposed, so show a fixed partial fill
      // plus the animated indicator track for a subtle "in flight" feel.
      return ColoredBox(
        color: scheme.primary,
        child: Opacity(opacity: 0.45, child: const LinearProgressIndicator()),
      );
    }
    return ColoredBox(color: scheme.primary.withValues(alpha: 0.15));
  }
}

/// One paragraph of the original text with its translation bubble,
/// loading/error states, tap-to-translate and ask-AI affordances.
class _ParagraphView extends StatelessWidget {
  final String paragraphId;
  final String text;
  final double fontSize;
  final double lineHeight;
  final FontFamily fontFamily;
  final void Function(String id, String text) onTranslate;
  final void Function(String passage) onAskAi;
  final Future<void> Function(String id) onRetranslate;

  const _ParagraphView({
    required this.paragraphId,
    required this.text,
    required this.fontSize,
    required this.lineHeight,
    required this.fontFamily,
    required this.onTranslate,
    required this.onAskAi,
    required this.onRetranslate,
  });

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final isLoading = state.loadingParagraphs.contains(paragraphId);
    // While a chapter translation runs, every remaining paragraph is marked
    // as loading; only the ones in the chunk currently in flight get a
    // spinner so the chunk-by-chunk progress is visible in the text.
    final showSpinner = isLoading && state.currentChunkParagraphs.contains(
      paragraphId,
    );
    final showQueued =
        isLoading && !showSpinner && state.translating;
    final error = state.errorFor(paragraphId);
    final result = state.chapterTranslations[paragraphId];
    final showNotes = state.showNotes;
    final scheme = context.colors;
    final issues = state.issuesFor(paragraphId);

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () => onTranslate(paragraphId, text),
      onLongPress: () => onAskAi(text),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              text,
              style: TextStyle(
                fontSize: fontSize,
                height: lineHeight,
                fontFamily: fontFamily.name,
              ),
            ),
            if (showSpinner)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  children: [
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: scheme.primary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Translating…',
                      style: TextStyle(
                        fontSize: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              )
            else if (showQueued)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  children: [
                    Icon(
                      Icons.hourglass_empty_rounded,
                      size: 13,
                      color: scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Queued…',
                      style: TextStyle(
                        fontSize: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            if (error != null && !isLoading)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  error,
                  style: TextStyle(fontSize: 13, color: scheme.error),
                ),
              ),
            if (result != null) ...[
              if (issues.isNotEmpty) ...[
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Icon(
                        Icons.warning_amber_rounded,
                        size: 14,
                        color: scheme.error,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Wrap(
                        spacing: 10,
                        runSpacing: 2,
                        children: [
                          for (final issue in issues)
                            Text(
                              issue.label,
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.error,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 10),
              if (state.bilingualMode == 'interleaved')
                _InterleavedTranslation(result: result)
              else if (state.bilingualMode == 'sideBySide')
                _SideBySideTranslation(
                  sourceText: text,
                  result: result,
                  fontSize: fontSize,
                  lineHeight: lineHeight,
                  fontFamily: fontFamily,
                  showNotes: showNotes,
                  onRetranslate: () => onRetranslate(paragraphId),
                )
              else
                _BoxedTranslation(
                  result: result,
                  fontSize: fontSize,
                  lineHeight: lineHeight,
                  showNotes: showNotes,
                  onRetranslate: () => onRetranslate(paragraphId),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Shared "re-translate" icon button used by the boxed and side-by-side
/// layouts. The inner GestureDetector claims the tap before the paragraph's
/// outer tap-to-translate handler.
Widget _retranslateButton(ColorScheme scheme, Future<void> Function() onTap) {
  return GestureDetector(
    onTap: onTap,
    child: Tooltip(
      message: 'Re-translate this paragraph',
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Icon(Icons.refresh_rounded, size: 16, color: scheme.primary),
      ),
    ),
  );
}

/// Translation under the source paragraph with no container chrome
/// (interleaved bilingual mode).
class _InterleavedTranslation extends StatelessWidget {
  final TranslationResult result;

  const _InterleavedTranslation({required this.result});

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final note = result.note;
    final hasNote = note != null && note.trim().isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SelectableText(
          result.translation,
          style: TextStyle(
            fontSize: 15,
            height: 1.5,
            color: scheme.onSurfaceVariant,
          ),
        ),
        if (hasNote) ...[
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.lightbulb_outline, size: 13, color: scheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  note,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    fontStyle: FontStyle.italic,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Source and translation as two columns separated by a divider
/// (side-by-side bilingual mode). Intentionally per-paragraph: each page
/// column stays coherent without a page-level split layout.
class _SideBySideTranslation extends StatelessWidget {
  final String sourceText;
  final TranslationResult result;
  final double fontSize;
  final double lineHeight;
  final FontFamily fontFamily;
  final bool showNotes;
  final Future<void> Function() onRetranslate;

  const _SideBySideTranslation({
    required this.sourceText,
    required this.result,
    required this.fontSize,
    required this.lineHeight,
    required this.fontFamily,
    required this.showNotes,
    required this.onRetranslate,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final langName = context.read<AppState>().llmConfig.targetLanguageName;
    final note = result.note;
    final hasNote = showNotes && note != null && note.trim().isNotEmpty;
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.3)),
        color: scheme.primaryContainer.withValues(alpha: 0.18),
      ),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: SelectableText(
                  sourceText,
                  style: TextStyle(
                    fontSize: fontSize,
                    height: lineHeight,
                    fontFamily: fontFamily.name,
                  ),
                ),
              ),
            ),
            VerticalDivider(
              width: 1,
              thickness: 1,
              color: scheme.primary.withValues(alpha: 0.3),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.translate_rounded, size: 13, color: scheme.primary),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            langName,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: scheme.primary,
                            ),
                          ),
                        ),
                        _retranslateButton(scheme, onRetranslate),
                      ],
                    ),
                    const SizedBox(height: 4),
                    SelectableText(
                      result.translation,
                      style: TextStyle(
                        fontSize: fontSize * 0.95,
                        height: lineHeight,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    if (hasNote) ...[
                      const SizedBox(height: 6),
                      Text(
                        note,
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.4,
                          fontStyle: FontStyle.italic,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The default bordered translation card (bilingual mode off).
class _BoxedTranslation extends StatelessWidget {
  final TranslationResult result;
  final double fontSize;
  final double lineHeight;
  final bool showNotes;
  final Future<void> Function() onRetranslate;

  const _BoxedTranslation({
    required this.result,
    required this.fontSize,
    required this.lineHeight,
    required this.showNotes,
    required this.onRetranslate,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final langName = context.read<AppState>().llmConfig.targetLanguageName;
    final note = result.note;
    final hasNote = showNotes && note != null && note.trim().isNotEmpty;
    return Container(
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.primaryContainer.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.translate_rounded, size: 14, color: scheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  langName,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: scheme.primary,
                  ),
                ),
              ),
              _retranslateButton(scheme, onRetranslate),
            ],
          ),
          const SizedBox(height: 6),
          SelectableText(
            result.translation,
            style: TextStyle(fontSize: fontSize * 0.95, height: lineHeight),
          ),
          if (hasNote) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.lightbulb_outline, size: 14),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(note, style: const TextStyle(fontSize: 12.5)),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Bottom sheet with typography and reading-mode controls.
class _ReaderControlsSheet extends StatelessWidget {
  const _ReaderControlsSheet();

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final colors = context.colors;
    final texts = context.texts;

    Widget valueChip(String label) => Container(
      width: 56,
      padding: const EdgeInsets.symmetric(vertical: 5),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: colors.onSurfaceVariant,
        ),
      ),
    );

    Widget sliderRow({
      required IconData icon,
      required Widget slider,
      required String chipLabel,
    }) => Row(
      children: [
        Icon(icon, size: 20, color: colors.onSurfaceVariant),
        const SizedBox(width: 12),
        Expanded(child: slider),
        const SizedBox(width: 12),
        valueChip(chipLabel),
      ],
    );

    return SafeArea(
      child: SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.7,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SheetHandle(),
                const SizedBox(height: 10),
                Text('Reading', style: texts.titleLarge),
                const SizedBox(height: 18),
                sliderRow(
                  icon: Icons.format_size_rounded,
                  slider: Slider(
                    value: state.fontSize.clamp(14, 28),
                    min: 14,
                    max: 28,
                    divisions: 14,
                    label: state.fontSize.toStringAsFixed(0),
                    onChanged: (v) => state.setFontSize(v),
                  ),
                  chipLabel: '${state.fontSize.toStringAsFixed(0)} pt',
                ),
                sliderRow(
                  icon: Icons.space_bar_rounded,
                  slider: Slider(
                    value: state.lineHeight.clamp(1.2, 2.2),
                    min: 1.2,
                    max: 2.2,
                    divisions: 10,
                    label: state.lineHeight.toStringAsFixed(1),
                    onChanged: (v) => state.setLineHeight(v),
                  ),
                  chipLabel: state.lineHeight.toStringAsFixed(1),
                ),
                sliderRow(
                  icon: Icons.border_outer_rounded,
                  slider: Slider(
                    value: state.margins.clamp(16, 64),
                    min: 16,
                    max: 64,
                    divisions: 12,
                    label: state.margins.toStringAsFixed(0),
                    onChanged: (v) => state.setMargins(v),
                  ),
                  chipLabel: state.margins.toStringAsFixed(0),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(
                      Icons.font_download_rounded,
                      size: 20,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 12),
                    Text('Font', style: texts.labelLarge),
                    const SizedBox(width: 20),
                    ToggleButtons(
                      isSelected: [
                        state.fontFamily == 'serif',
                        state.fontFamily == 'sans',
                      ],
                      onPressed: (i) =>
                          state.setFontFamily(i == 0 ? 'serif' : 'sans'),
                      borderRadius: BorderRadius.circular(10),
                      fillColor: colors.primary.withValues(alpha: 0.18),
                      selectedColor: colors.primary,
                      constraints: const BoxConstraints(
                        minHeight: 38,
                        minWidth: 44,
                      ),
                      children: const [
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 16),
                          child: Text(
                            'Serif',
                            style: TextStyle(fontFamily: 'serif'),
                          ),
                        ),
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 16),
                          child: Text('Sans'),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(
                      Icons.palette_rounded,
                      size: 20,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 12),
                    Text('Theme', style: texts.labelLarge),
                    const SizedBox(width: 20),
                    ToggleButtons(
                      isSelected: [
                        state.readTheme == 'light',
                        state.readTheme == 'dark',
                        state.readTheme == 'sepia',
                      ],
                      onPressed: (i) =>
                          state.setReadTheme(['light', 'dark', 'sepia'][i]),
                      borderRadius: BorderRadius.circular(10),
                      fillColor: colors.primary.withValues(alpha: 0.18),
                      selectedColor: colors.primary,
                      constraints: const BoxConstraints(
                        minHeight: 38,
                        minWidth: 44,
                      ),
                      children: const [
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 16),
                          child: Text('Light'),
                        ),
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 16),
                          child: Text('Dark'),
                        ),
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 16),
                          child: Text('Sepia'),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(
                      Icons.view_agenda_rounded,
                      size: 20,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 12),
                    Text('Layout', style: texts.labelLarge),
                    const SizedBox(width: 20),
                    ToggleButtons(
                      isSelected: [
                        state.pageView == 'single',
                        state.pageView == 'double',
                      ],
                      onPressed: (i) =>
                          state.setPageView(i == 0 ? 'single' : 'double'),
                      borderRadius: BorderRadius.circular(10),
                      fillColor: colors.primary.withValues(alpha: 0.18),
                      selectedColor: colors.primary,
                      constraints: const BoxConstraints(
                        minHeight: 38,
                        minWidth: 44,
                      ),
                      children: const [
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 16),
                          child: Text('Single'),
                        ),
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 16),
                          child: Text('Two'),
                        ),
                      ],
                    ),
                  ],
                ),
                Row(
                  children: [
                    const SizedBox(width: 4),
                    const Icon(Icons.translate, size: 18),
                    const SizedBox(width: 10),
                    const Text('Bilingual view',
                        style:
                            TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                    const Spacer(),
                    ToggleButtons(
                      isSelected: [
                        state.bilingualMode == 'off',
                        state.bilingualMode == 'interleaved',
                        state.bilingualMode == 'sideBySide',
                      ],
                      onPressed: (i) => state.setBilingualMode(
                          ['off', 'interleaved', 'sideBySide'][i]),
                      borderRadius: BorderRadius.circular(10),
                      fillColor: colors.primary.withValues(alpha: 0.18),
                      selectedColor: colors.primary,
                      constraints:
                          const BoxConstraints(minHeight: 38, minWidth: 44),
                      children: const [
                        Icon(Icons.close, size: 18),
                        Icon(Icons.view_day_outlined, size: 18),
                        Icon(Icons.view_column_outlined, size: 18),
                      ],
                    ),
                  ],
                ),
                const Divider(height: 28),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Show AI notes'),
                  subtitle: const Text(
                    'Short grammar / word notes under translations',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  value: state.showNotes,
                  onChanged: state.setShowNotes,
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Show flagged paragraphs only'),
                  subtitle: const Text(
                    'Hide paragraphs without validation flags',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  value: state.flaggedOnly,
                  onChanged: state.setFlaggedOnly,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
