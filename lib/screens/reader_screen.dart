import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart'
    show KeyEvent, KeyDownEvent, KeyRepeatEvent, LogicalKeyboardKey;
import 'package:provider/provider.dart';

import '../app.dart';
import '../models/models.dart';
import '../services/llm_client.dart';
import '../services/sentence_splitter.dart';
import '../services/spread_paginator.dart';
import '../services/style_rules.dart';
import '../state/app_state.dart';
import '../widgets/glossary_sheet.dart';
import '../widgets/hover_words.dart';
import '../widgets/page_swipe_detector.dart';
import '../widgets/translation_style_options.dart';
import 'settings_screen.dart';

/// [base] (the dark app theme) turned into a light reading theme on [paper].
/// Everything the reader shows takes its colour from here: changing only the
/// colour scheme would leave the dark theme's near-white text on the page.
ThemeData _paperTheme(ThemeData base, ColorScheme scheme, Color paper) {
  final ink = scheme.onSurface;
  return base.copyWith(
    colorScheme: scheme,
    scaffoldBackgroundColor: paper,
    canvasColor: paper,
    textTheme: base.textTheme.apply(bodyColor: ink, displayColor: ink),
    iconTheme: base.iconTheme.copyWith(color: scheme.onSurfaceVariant),
    appBarTheme: base.appBarTheme.copyWith(
      backgroundColor: paper,
      foregroundColor: ink,
      titleTextStyle: base.appBarTheme.titleTextStyle?.copyWith(color: ink),
    ),
    bottomSheetTheme: base.bottomSheetTheme.copyWith(backgroundColor: paper),
    dialogTheme: base.dialogTheme.copyWith(backgroundColor: paper),
    dividerTheme: base.dividerTheme.copyWith(color: scheme.outlineVariant),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: scheme.primary,
        foregroundColor: scheme.onPrimary,
      ),
    ),
  );
}

/// Warm sepia paper: brown ink instead of pure black for a softer contrast.
ThemeData _sepiaReaderTheme(ThemeData base) {
  const paper = Color(0xFFF4ECD8);
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF8A6F4E),
    brightness: Brightness.light,
  ).copyWith(surface: paper, onSurface: const Color(0xFF4A382B));
  return _paperTheme(base, scheme, paper);
}

/// Light reading variant: the app seed on the light scheme.
ThemeData _lightReaderTheme(ThemeData base) => _paperTheme(
  base,
  ColorScheme.fromSeed(seedColor: AppColors.seed, brightness: Brightness.light),
  AppColors.lightScaffold,
);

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
  List<List<PageSlice>> _chapterPages = [];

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
    final paragraphs = parsed.chapters[index].paragraphs;
    // Scroll mode lays the whole chapter out as one continuous page.
    final scrollMode = s.scrollMode == 'scroll';
    final doubleMode = s.pageView == 'double' && !scrollMode;
    // Translations arrive while the page is being read. Leaving room for them
    // from the start keeps paragraphs from moving to another page meanwhile.
    final withTranslation =
        s.translating ||
        s.chapterTranslations.isNotEmpty ||
        (s.autoTranslate && s.aiConfigured);
    // Measuring a chapter is too slow for every rebuild.
    final chapterKey = '${identityHashCode(parsed)}:$index';
    _flaggedOnlyLaidOut = s.flaggedOnly;
    _ensureImageRatios(parsed.chapters[index]);
    final layoutKey = [
      chapterKey,
      doubleMode,
      scrollMode,
      s.fontSize,
      s.lineHeight,
      s.fontFamily,
      s.margins,
      s.bilingualMode,
      s.showNotes,
      withTranslation,
      if (withTranslation) s.chapterTranslations.length,
      // A translation being typed pushes text onto the next page, so lay out
      // again about every line of it.
      for (final id in s.loadingParagraphs)
        if (s.partialFor(id) != null || s.streamingFor(id) != null)
          '$id:${s.partialFor(id)?.sentences.length}:'
              '${(s.streamingFor(id)?.length ?? 0) ~/ 24}',
      _pageMetrics,
      _imageAspect.length,
      if (s.flaggedOnly) indices,
    ].join('|');
    if (layoutKey != _layoutKey) {
      // The same chapter laid out anew stays at the paragraph being read.
      final visible = chapterKey == _layoutChapter
          ? _visibleSlices(double: _layoutDouble)
          : const <PageSlice>[];
      _chapterPages = _paginateChapter(
        indices,
        paragraphs,
        withTranslation,
        doubleMode: doubleMode,
        imageRatios: {
          for (final e in parsed.chapters[index].imageEntries.entries)
            e.key: _imageAspect[e.value] ?? 0.75,
        },
      );
      _layoutKey = layoutKey;
      _layoutChapter = chapterKey;
      _layoutDouble = doubleMode;
      if (visible.isNotEmpty) {
        final page = _chapterPages.lastIndexWhere(
          (p) => p.isNotEmpty && _startsBy(p.first, visible.first),
        );
        if (page >= 0) _pageIndex = doubleMode ? page ~/ 2 : page;
      }
    }
    final units = _unitCount();
    _pageIndex = units == 0 ? 0 : _pageIndex.clamp(0, units - 1);
  }

  // What [_chapterPages] was laid out for.
  String _layoutKey = '';
  String _layoutChapter = '';
  bool _layoutDouble = false;

  /// Whether [a] starts at or before the start of [b].
  static bool _startsBy(PageSlice a, PageSlice b) =>
      a.paragraph < b.paragraph ||
      (a.paragraph == b.paragraph && a.from <= b.from);

  static PageSlice _whole(int paragraph) =>
      (paragraph: paragraph, from: 0, to: null);

  // Last flagged-only value used to lay out _chapterPages; the Consumer
  // builder compares against it to detect filter changes that need a
  // re-pagination (see build()).
  bool _flaggedOnlyLaidOut = false;

  /// The size of one page column, and the text style and scale
  /// its text is measured with. Set before pagination.
  ({Size size, TextStyle style, TextScaler scaler})? _pageMetrics;

  // Inline image handling: chapter images (zip entry name -> intrinsic aspect
  // ratio height/width). Sizes are decoded lazily so pagination can reserve
  // the right page space once known; ratios persist across chapters.
  final Map<String, double> _imageAspect = {};
  final Set<String> _imageRatiosRequested = {};
  Size? _viewportSize;

  static const _singleMaxWidth = 720.0;
  static const _spreadMaxWidth = 1200.0;
  static const _spreadGap = 48.0;
  static const _pageTop = 16.0;
  static const _pageBottom = 24.0;

  void _updatePageMetrics(
    BuildContext context,
    double margins, {
    required bool doubleMode,
    Size? viewportSize,
  }) {
    final media = MediaQuery.of(context);
    final availableHeight =
        viewportSize?.height ??
        (media.size.height -
            media.padding.vertical -
            (kToolbarHeight + 2) -
            (kMinInteractiveDimension + 16));
    final availableWidth = viewportSize?.width ?? media.size.width;
    final height = availableHeight - _pageTop - _pageBottom;
    final width = doubleMode
        ? (min(availableWidth, _spreadMaxWidth) - 2 * margins - _spreadGap) / 2
        : min(availableWidth, _singleMaxWidth) - 2 * margins;
    _pageMetrics = (
      size: Size(max(width, 80), max(height, 120)),
      style: DefaultTextStyle.of(context).style.merge(
        Theme.of(context).textTheme.bodyMedium?.copyWith(
          // Colour does not matter here and would only cause new layouts.
          color: Colors.black,
        ),
      ),
      scaler: media.textScaler,
    );
  }

  List<List<PageSlice>> _paginateChapter(
    List<int> indices,
    List<String> paragraphs,
    bool withTranslation, {
    required bool doubleMode,
    Map<int, double> imageRatios = const {},
  }) {
    final metrics = _pageMetrics;
    // Not built yet: any layout will do, the first build makes the real one.
    if (metrics == null) {
      return doubleMode
          ? [indices.map(_whole).toList(), const []]
          : [indices.map(_whole).toList()];
    }

    final s = context.read<AppState>();
    // Scroll mode: pretend the page is arbitrarily tall so every slice
    // lands on a single page (the caller forces single-column layout).
    final scrollMode = s.scrollMode == 'scroll';
    final pageHeight = scrollMode ? 1e9 : metrics.size.height;
    final width = metrics.size.width;
    final family = FontFamily.fromName(s.fontFamily);
    final style = metrics.style.copyWith(
      fontSize: s.fontSize,
      height: s.lineHeight,
      fontFamily: family.families.first,
      fontFamilyFallback: family.families,
    );
    // Height at [width], and the length of the text on a single line.
    (double, double) measure(
      String text,
      double width, {
      TextStyle? customStyle,
    }) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: customStyle ?? style),
        textDirection: TextDirection.ltr,
        textScaler: metrics.scaler,
      )..layout(maxWidth: width);
      final result = (painter.height, painter.maxIntrinsicWidth);
      painter.dispose();
      return result;
    }

    const padding = 20.0; // around every paragraph
    // Translations run a little longer than their source, in smaller type.
    const growth = 1.15;
    final line = metrics.scaler.scale(s.fontSize) * s.lineHeight;
    // Only the plain text and the line-by-line view can break in a paragraph.
    final lineByLine = s.bilingualMode == 'interleaved';
    final sentences = {
      for (final i in indices) i: splitSentences(paragraphs[i]),
    };
    double notes(int n) => s.showNotes ? n * 17.0 : 0;

    final transStyle = style.copyWith(
      fontSize: s.fontSize * 0.95,
      height: s.lineHeight,
    );
    double translationHeight(String text) =>
        measure(text, width, customStyle: transStyle).$1;

    final heights = <(int, int, int), double>{};
    double heightOf(
      int p,
      int from,
      int to,
    ) => heights.putIfAbsent((p, from, to), () {
      if (imageRatios.containsKey(p)) return width * imageRatios[p]! + padding;
      final text = paragraphs[p];
      final all = sentences[p]!;
      final whole = !lineByLine || (from == 0 && to >= all.length);
      if (!withTranslation) {
        final part = whole ? text : all.sublist(from, to).join(' ');
        return measure(part, width).$1 + padding;
      }
      if (lineByLine) {
        // Match what _LineByLine renders: the translated sentences, the one
        // being translated, and ONE plain block of the sentences after it.
        final loading = s.loadingParagraphs.contains('p-$p');
        final finished = s.chapterTranslations['p-$p'];
        final pairs =
            finished?.sentences ??
            (loading
                ? (s.partialFor('p-$p')?.sentences ?? const <SentencePair>[])
                : null);
        if (pairs == null) {
          final part = all.sublist(from, to).join(' ');
          return measure(part, width).$1 + padding;
        }
        var height = padding;
        for (var i = from; i < min(to, pairs.length); i++) {
          height +=
              measure(all[i], width).$1 +
              2 +
              translationHeight(pairs[i].translation) +
              14;
        }
        var next = max(from, pairs.length);
        if (loading && next == pairs.length && next < to) {
          final (source, length) = measure(all[next], width);
          // Room for the whole translation from the start, more once what has
          // been typed turns out longer than that.
          var translated =
              (length * 0.95 * growth / width).ceil() * line * 0.95;
          final typed = s.streamingFor('p-$p');
          if (typed != null) {
            translated = max(translated, translationHeight('$typed▌'));
          }
          height += source + 2 + translated + 14;
          next++;
        }
        if (next < to) {
          height += measure(all.sublist(next, to).join(' '), width).$1 + 14;
        }
        // The re-translate button and the notes close the paragraph.
        if (to >= all.length && finished != null) {
          height += max(20, notes(all.length));
        }
        return height;
      }
      final finished = s.chapterTranslations['p-$p'];
      if (s.bilingualMode == 'sideBySide') {
        final colWidth = max(width / 2 - 21, 40.0);
        final (sourceCol, _) = measure(text, colWidth);
        if (finished != null) {
          final transStyle = style.copyWith(
            fontSize: s.fontSize * 0.95,
            height: s.lineHeight,
          );
          final (transCol, _) = measure(
            finished.translation,
            colWidth,
            customStyle: transStyle,
          );
          return max(sourceCol, transCol) + 50 + notes(all.length) + padding;
        }
        return sourceCol * growth + 50 + notes(all.length) + padding;
      }
      final (source, _) = measure(text, width);
      if (finished != null) {
        final transStyle = style.copyWith(
          fontSize: s.fontSize * 0.95,
          height: s.lineHeight,
        );
        final (transH, _) = measure(
          finished.translation,
          width,
          customStyle: transStyle,
        );
        return source + transH + 70 + notes(all.length) + padding;
      }
      final typed = [
        s.partialFor('p-$p')?.translation,
        s.streamingFor('p-$p'),
      ].nonNulls.join(' ');
      final translated = typed.isEmpty
          ? source * growth
          : max(source * growth, translationHeight('$typed▌'));
      return source + translated + 70 + notes(all.length) + padding;
    });

    final counts = {
      for (final i in indices) i: lineByLine ? max(1, sentences[i]!.length) : 1,
    };
    return doubleMode
        ? paginateSpreads(counts, heightOf: heightOf, pageHeight: pageHeight)
        : paginatePages(counts, heightOf: heightOf, pageHeight: pageHeight);
  }

  /// Number of navigable units in the current chapter: one per page in
  /// single mode, one per two-page spread in double mode. [_pageIndex]
  /// addresses this unit (spread index when in double mode).
  int _unitCount() {
    final pages = _chapterPages.length;
    if (pages == 0) return 0;
    final s = context.read<AppState>();
    if (s.scrollMode != 'scroll' && s.pageView == 'double') {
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
    _autoTranslateTimer?.cancel();
    _autoAdvanceTimer?.cancel();
    _scrollController.dispose();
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
      _loadAndMaybeAutoTranslate(parsed, index);
    } else if (index != _lastChapterIndex) {
      _loadAndMaybeAutoTranslate(parsed, index);
    }
    _lastChapterIndex = index;
  }

  Future<void> _loadAndMaybeAutoTranslate(ParsedBook parsed, int index) async {
    final state = context.read<AppState>();
    await state.loadChapterTranslations(parsed, index);
    if (!mounted) return;
    _rebuildChapterPages();
    if (state.currentChapterIndex == index) _scheduleAutoTranslate();
  }

  String? _lastVariant;

  /// A new language, model, book type or style shows its own translations;
  /// auto-translate then fills in the page being read.
  void _followVariant(String variant) {
    final changed = _lastVariant != null && _lastVariant != variant;
    _lastVariant = variant;
    if (changed) _scheduleAutoTranslate();
  }

  Timer? _autoTranslateTimer;

  /// Translates the page the reader settles on. The short wait keeps quick
  /// page flips from sending a request for every page passed on the way.
  void _scheduleAutoTranslate() {
    _autoTranslateTimer?.cancel();
    final state = context.read<AppState>();
    if (!state.autoTranslate || !state.aiConfigured) return;
    _autoTranslateTimer = Timer(const Duration(milliseconds: 400), () {
      if (mounted) _translateCurrentPage(showCompletionSnackBar: false);
    });
  }

  /// Set when the reader reached a page while another one was still being
  /// translated; that page is translated once the running one is done.
  bool _pageWaiting = false;

  Timer? _autoAdvanceTimer;

  /// After a page finished translating on its own, briefly shows the result
  /// and then turns to the next page, so auto-translation walks through the
  /// whole book without the reader touching anything. Stops at the end of
  /// the book; any manual page turn or setting change cancels the pause.
  void _maybeAutoAdvanceAfterAutoTranslate() {
    _autoAdvanceTimer?.cancel();
    final state = context.read<AppState>();
    if (!state.autoTranslate || !state.aiConfigured || !mounted) return;
    // Scroll mode reads a continuous column; auto page-turn has no meaning.
    if (state.scrollMode == 'scroll') return;
    final chapter = state.currentChapterIndex;
    final page = _pageIndex;
    _autoAdvanceTimer = Timer(const Duration(seconds: 2), () {
      if (!mounted) return;
      final current = context.read<AppState>();
      if (!current.autoTranslate || !current.aiConfigured) return;
      // A manual page change took over while waiting.
      if (current.currentChapterIndex != chapter || _pageIndex != page) {
        return;
      }
      final chapters = current.parsedBook?.chapters.length ?? 0;
      if (current.currentChapterIndex < chapters - 1 &&
          _pageIndex >= _unitCount() - 1) {
        _goToChapter(chapter + 1);
      } else if (_pageIndex < _unitCount() - 1) {
        _turnPage(forward: true);
      }
      // Otherwise: last page of the last chapter — nothing left to do.
    });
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
        _scrollController.jumpTo(position.maxScrollExtent * _scrollFraction);
      }
    });
  }

  void _scrollToTop() {
    setState(() => _scrollFraction = 0.0);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
  }

  void _goToChapter(int index, {bool atLastPage = false}) {
    _autoAdvanceTimer?.cancel();
    final state = context.read<AppState>();
    if (state.translating) state.cancelTranslation();
    state.goToChapter(index);
    _ensureChapterTranslations();
    setState(() {
      _pageIndex = 0;
      _rebuildChapterPages();
      final units = _unitCount();
      if (atLastPage && units > 0) _pageIndex = units - 1;
    });
    _scrollToTop();
  }

  /// Whether there is a page before (or after) the current one in the book.
  bool _canTurnPage({required bool forward}) {
    final state = context.read<AppState>();
    final chapters = state.parsedBook?.chapters.length ?? 0;
    return forward
        ? _pageIndex < _unitCount() - 1 ||
              state.currentChapterIndex < chapters - 1
        : _pageIndex > 0 || state.currentChapterIndex > 0;
  }

  /// Turns one page (one spread in double mode), for the bottom buttons,
  /// swipes and the keyboard alike. Past the chapter's last page the next
  /// chapter opens; before its first page, the previous chapter's last page.
  void _turnPage({required bool forward}) {
    _autoAdvanceTimer?.cancel();
    if (!_canTurnPage(forward: forward)) return;
    final state = context.read<AppState>();
    final target = _pageIndex + (forward ? 1 : -1);
    if (target >= 0 && target < _unitCount()) {
      // A running translation carries on: see [_pageWaiting].
      setState(() => _pageIndex = target);
      _scrollToTop();
      _scheduleAutoTranslate();
    } else if (forward) {
      _goToChapter(state.currentChapterIndex + 1);
    } else {
      _goToChapter(state.currentChapterIndex - 1, atLastPage: true);
    }
  }

  /// Handles page-turning keyboard shortcuts. Returns true when the key was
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

    _turnPage(forward: isNext);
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
      unawaited(state.indexWords([text]));
    } on LlmException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      // Error is surfaced inline via state.errorFor(id).
    }
  }

  /// What is on the current page, or on both pages of the current spread.
  List<PageSlice> _visibleSlices({bool? double}) {
    double ??= context.read<AppState>().pageView == 'double';
    final perUnit = double ? 2 : 1;
    return _chapterPages
        .skip(_pageIndex * perUnit)
        .take(perUnit)
        .expand((page) => page)
        .toList();
  }

  /// Chapter indices of the paragraphs on the current page or spread, also
  /// those that began on the page before or go on after it.
  Set<int> _visibleParagraphs() => {
    for (final slice in _visibleSlices()) slice.paragraph,
  };

  void _ensureImageRatios(BookChapter chapter) {
    var queued = false;
    final bytes0 = context.read<AppState>().parsedBook;
    for (final entry in chapter.imageEntries.values) {
      if (_imageAspect.containsKey(entry) ||
          _imageRatiosRequested.contains(entry)) {
        continue;
      }
      _imageRatiosRequested.add(entry);
      final bytes = bytes0?.imageBytes[entry];
      if (bytes == null) continue;
      queued = true;
      _decodeImageRatio(entry, bytes);
    }
    if (queued && mounted) {
      setState(() {});
    }
  }

  Future<void> _decodeImageRatio(String entry, List<int> bytes) async {
    try {
      final codec = await ui.instantiateImageCodec(Uint8List.fromList(bytes));
      final frame = await codec.getNextFrame();
      final ratio = frame.image.height / frame.image.width;
      frame.image.dispose();
      if (!mounted) return;
      setState(() {
        _imageAspect[entry] = ratio;
        _rebuildChapterPages();
      });
    } catch (_) {
      // Keep the default 0.75 ratio on decode failure.
    }
  }

  /// Asks what to clear, then forgets those translations.
  Future<void> _clearTranslations() async {
    final state = context.read<AppState>();
    final chapter = state.parsedBook?.chapters[state.currentChapterIndex];
    if (chapter == null) return;
    final scope = await showDialog<String>(
      context: context,
      builder: (themeContext) => Theme(
        data: _readThemeOf(themeContext, state.readTheme),
        child: Builder(
          builder: (dialogContext) {
            Widget option(String value, String title, String detail) =>
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(dialogContext, value),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: dialogContext.texts.titleSmall),
                      Text(
                        detail,
                        style: dialogContext.texts.bodySmall?.copyWith(
                          color: dialogContext.colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                );
            return SimpleDialog(
              title: Text(
                'Clear translations',
                style: dialogContext.texts.titleLarge,
              ),
              children: [
                option(
                  'page',
                  'This page',
                  'In the current language and style',
                ),
                option(
                  'chapter',
                  'This chapter',
                  'In the current language and style',
                ),
                option(
                  'book',
                  'Whole book',
                  'In every language and style. This cannot be undone.',
                ),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 16),
                    child: TextButton(
                      onPressed: () => Navigator.pop(dialogContext),
                      child: const Text('Cancel'),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
    if (scope == null || !mounted) return;
    switch (scope) {
      case 'page':
        await state.clearTranslations(
          _visibleParagraphs()
              .where((i) => !chapter.imageEntries.containsKey(i))
              .map((i) => 'p-$i'),
        );
      case 'chapter':
        await state.clearTranslations([
          for (var i = 0; i < chapter.paragraphs.length; i++)
            if (!chapter.imageEntries.containsKey(i)) 'p-$i',
        ]);
      case 'book':
        await state.clearBookTranslations();
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Translations cleared')));
  }

  /// Clears the current chapter's translations, then runs every paragraph
  /// through the translator again. Useful after fixing a glossary entry or
  /// tweaking the prompt: a plain re-translate would be a no-op because
  /// already-cached paragraphs are skipped.
  Future<void> _retranslateChapter() async {
    final state = context.read<AppState>();
    final parsed = state.parsedBook;
    if (parsed == null) return;
    if (!state.aiConfigured) {
      _promptConfigureAi();
      return;
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (themeContext) => Theme(
        data: _readThemeOf(themeContext, state.readTheme),
        child: Builder(
          builder: (dialogContext) => SimpleDialog(
            title: Text(
              'Retranslate chapter',
              style: dialogContext.texts.titleLarge,
            ),
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(
                  'Existing translations for this chapter will be replaced. '
                  'This is useful after editing glossary terms.',
                  style: dialogContext.texts.bodySmall?.copyWith(
                    color: dialogContext.colors.onSurfaceVariant,
                  ),
                ),
              ),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: Padding(
                  padding: const EdgeInsets.only(right: 16),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(dialogContext, false),
                        child: const Text('Cancel'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: () => Navigator.pop(dialogContext, true),
                        child: const Text('Retranslate'),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (confirm != true || !mounted) return;
    final chapter = parsed.chapters[state.currentChapterIndex];
    try {
      await state.clearTranslations([
        for (var i = 0; i < chapter.paragraphs.length; i++) 'p-$i',
      ]);
      if (!mounted) return;
      final ids = [
        for (var i = 0; i < chapter.paragraphs.length; i++)
          if (!chapter.imageEntries.containsKey(i)) 'p-$i',
      ];
      final texts = {
        for (var i = 0; i < chapter.paragraphs.length; i++)
          if (!chapter.imageEntries.containsKey(i))
            'p-$i': chapter.paragraphs[i],
      };
      final finished = await state.translatePage(
        parsed,
        state.currentChapterIndex,
        ids,
        texts,
      );
      if (!mounted) return;
      if (!finished) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Another translation is already running'),
          ),
        );
        return;
      }
      // Translated text changes chunk sizes, so pagination must be rebuilt.
      setState(_rebuildChapterPages);
      final failed = ids.where((id) => state.errorFor(id) != null).length;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            failed == 0
                ? 'Chapter retranslated'
                : 'Chapter retranslated with $failed failed paragraph(s) — tap a paragraph to retry',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      final message = e is LlmException ? e.message : 'Error: $e';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  /// Translates only the paragraphs currently visible on the current
  /// page (or two-page spread in double mode), so the reader gets an
  /// instant translation of what they are reading instead of waiting
  /// for the whole chapter. Already-cached paragraphs are skipped by
  /// the translation engine, so re-tapping after moving pages only
  /// translates the newly visible ones.
  Future<void> _translateCurrentPage({
    bool showCompletionSnackBar = true,
  }) async {
    final state = context.read<AppState>();
    final parsed = state.parsedBook;
    if (parsed == null) return;
    if (!state.aiConfigured) {
      _promptConfigureAi();
      return;
    }
    if (_chapterPages.isEmpty ||
        _pageIndex < 0 ||
        _pageIndex >= _chapterPages.length) {
      return;
    }
    if (state.translating) {
      _pageWaiting = true;
      return;
    }
    _pageWaiting = false;
    final index = state.currentChapterIndex;
    final chapter = parsed.chapters[index];
    final pageIndices = _visibleParagraphs();
    final ids = [
      for (final i in pageIndices)
        if (!chapter.imageEntries.containsKey(i)) 'p-$i',
    ];
    final texts = {
      for (final i in pageIndices)
        if (i < chapter.paragraphs.length &&
            !chapter.imageEntries.containsKey(i))
          'p-$i': chapter.paragraphs[i],
    };
    try {
      final finished = await state.translatePage(parsed, index, ids, texts);
      if (!mounted || !finished) return;
      unawaited(state.indexWords(texts.values));
      final turned = _pageWaiting;
      if (turned) {
        // The reader is on another page by now: translate that one.
        _pageWaiting = false;
        _scheduleAutoTranslate();
      }
      if (!showCompletionSnackBar) {
        // Auto-translated page: hand the reader over to the next page.
        if (!turned) _maybeAutoAdvanceAfterAutoTranslate();
        return;
      }
      final failed = ids.where((id) => state.errorFor(id) != null).length;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            failed > 0
                ? 'Page translated with $failed failed paragraph${failed == 1 ? '' : 's'} — tap a paragraph to retry'
                : 'Page translated',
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
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Error: $e')));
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
      builder: (themeContext) => Theme(
        data: _readThemeOf(themeContext, state.readTheme),
        child: StatefulBuilder(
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
                          color: colors.primaryContainer.withValues(
                            alpha: 0.25,
                          ),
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
    _showReaderSheet(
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

  /// Quality-gated retry: each paragraph is translated again with a hint
  /// describing its issues, and the new result only replaces the stored one
  /// when it is clean or strictly better. With [all] set, every paragraph of
  /// the chapter is retried (unflagged ones only adopt a clean result);
  /// otherwise only the flagged paragraphs are retried. Reports how many
  /// were fixed and how many kept their translation.
  Future<void> _retryChapterQuality({bool all = false}) async {
    final state = context.read<AppState>();
    final parsed = state.parsedBook;
    if (parsed == null) return;
    if (!state.aiConfigured) {
      _promptConfigureAi();
      return;
    }
    final chapter = parsed.chapters[state.currentChapterIndex];
    final ids =
        all
              ? [for (var i = 0; i < chapter.paragraphs.length; i++) 'p-$i']
              : state.flaggedParagraphs.toList()
          ..sort();
    if (ids.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            all
                ? 'This chapter has no paragraphs to retry'
                : 'No flagged paragraphs in this chapter',
          ),
        ),
      );
      return;
    }
    final failed = <String>[];
    var adopted = 0;
    for (final id in ids) {
      final index = int.tryParse(id.substring(2));
      if (index == null || index >= chapter.paragraphs.length) continue;
      try {
        if (await state.retryTranslationQuality(
          id,
          chapter.paragraphs[index],
          allowUnflagged: all,
        )) {
          adopted++;
        }
      } catch (e) {
        failed.add(e is LlmException ? e.message : 'Error: $e');
      }
    }
    if (!mounted) return;
    setState(_rebuildChapterPages);
    final kept = ids.length - adopted - failed.length;
    final label = all ? 'Retry all' : 'Retry';
    final message = failed.isNotEmpty
        ? '$label: $adopted fixed, $kept kept — ${failed.first}'
        : adopted == kept
        ? '$label: all $adopted retranslations improved'
        : '$label: $adopted fixed, $kept kept their translation';
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  void _showReaderControls() => _showReaderSheet(
    isScrollControlled: true,
    builder: (sheetContext) => _ReaderControlsSheet(
      onClearTranslations: () {
        Navigator.pop(sheetContext);
        _clearTranslations();
      },
      onRetranslateChapter: () {
        Navigator.pop(sheetContext);
        _retranslateChapter();
      },
      onRetryFlaggedQuality: () {
        Navigator.pop(sheetContext);
        _retryChapterQuality();
      },
      onRetryAllQuality: () {
        Navigator.pop(sheetContext);
        _retryChapterQuality(all: true);
      },
    ),
  );

  void _showGlossary() => _showReaderSheet(
    isScrollControlled: true,
    builder: (_) => const GlossarySheet(),
  );

  /// A bottom sheet in the reading theme. It follows the theme while open, so
  /// choosing one in the sheet shows on the sheet as well.
  void _showReaderSheet({
    required WidgetBuilder builder,
    bool isScrollControlled = false,
  }) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: isScrollControlled,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) {
        final mode = sheetContext.select<AppState, String>((s) => s.readTheme);
        final theme = _readThemeOf(sheetContext, mode);
        return Theme(
          data: theme,
          child: Material(
            color:
                theme.bottomSheetTheme.backgroundColor ??
                theme.colorScheme.surface,
            shape: theme.bottomSheetTheme.shape,
            clipBehavior: Clip.antiAlias,
            child: Builder(builder: builder),
          ),
        );
      },
    );
  }

  // ------------------------------------------------------------------ build ---

  @override
  Widget build(BuildContext context) {
    return Consumer<AppState>(
      builder: (context, state, _) {
        _ensureChapterTranslations();
        _followVariant(state.translationVariant);
        // The flagged-only filter changes which indices get paginated, but
        // nothing else re-runs pagination when the toggle flips — rebuild
        // the layout here (before any page reads _chapterPages) so the
        // empty "no flagged paragraphs" state is not masked by stale pages.
        if (state.flaggedOnly != _flaggedOnlyLaidOut) _rebuildChapterPages();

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

        final bool doubleMode = state.pageView == 'double';
        // Re-chunk the chapter whenever it (or the page size) changes and
        // clamp the current page so settings changes can't go out of range.
        _updatePageMetrics(
          context,
          state.margins,
          doubleMode: doubleMode,
          viewportSize: _viewportSize,
        );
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
            '${state.fontSize}:${state.lineHeight}:${state.margins}:${state.pageView}:${state.scrollMode}';
        if (chunkKey != _lastChunkKey) {
          final isFirst = _lastChunkKey.isEmpty;
          _lastChunkKey = chunkKey;
          if (!isFirst) {
            WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToTop());
          }
        }

        return Theme(
          data: _readThemeOf(context, state.readTheme),
          // A context below the Theme: everything here is in its colours.
          child: Builder(
            builder: (context) => Focus(
              autofocus: true,
              onKeyEvent: (node, event) => _handleChapterKey(event)
                  ? KeyEventResult.handled
                  : KeyEventResult.ignored,
              child: Scaffold(
                appBar: AppBar(
                  // Compact toolbar: keeps the actions row (Translate,
                  // settings…) visible while leaving room for the translating
                  // banner without a RenderFlex overflow on short screens.
                  toolbarHeight: 40,
                  bottom: PreferredSize(
                    // Overall book progress: completed chapters + this
                    // chapter's page position. Hidden at rest (chapter 0,
                    // top of book) to avoid a stray line. Kept at a constant
                    // 2px height: a size-changing `bottom` previously caused
                    // a RenderFlex overflow inside the AppBar's internal
                    // Column, so the translating banner now lives in the
                    // body instead (see _ReaderBodyStack).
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
                            : (index + _scrollFraction) /
                                  parsed.chapters.length;
                        if (progress <= 0.001) {
                          return const SizedBox(height: 2);
                        }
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
                    IconButton(
                      tooltip: state.translating
                          ? 'Translation in progress'
                          : 'Translate this page',
                      icon: const Icon(Icons.translate_rounded),
                      onPressed: state.translating
                          ? null
                          : _translateCurrentPage,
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
                    IconButton(
                      tooltip: 'Glossary',
                      icon: const Icon(Icons.menu_book_rounded),
                      onPressed: _showGlossary,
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
                          onPressed: _canTurnPage(forward: false)
                              ? () => _turnPage(forward: false)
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
                            border: Border.all(
                              color: context.colors.outlineVariant,
                            ),
                          ),
                          child: Text(
                            unitCount > 1
                                ? '${index + 1} / ${parsed.chapters.length} · p ${page + 1}/$unitCount'
                                : '${index + 1} / ${parsed.chapters.length}',
                            style: context.texts.labelMedium,
                          ),
                        ),
                        TextButton.icon(
                          onPressed: _canTurnPage(forward: true)
                              ? () => _turnPage(forward: true)
                              : null,
                          label: const Text('Next'),
                          icon: const Icon(Icons.chevron_right_rounded),
                        ),
                      ],
                    ),
                  ),
                ),
                body: Column(
                  children: [
                    // Translating banner lives in the body (not the AppBar's
                    // `bottom`) so its size change can never overflow the
                    // AppBar's internal layout column.
                    AnimatedSize(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      alignment: Alignment.topCenter,
                      child: state.translating
                          ? _TranslationBanner(state: state)
                          : const SizedBox(width: double.infinity),
                    ),
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final measured = constraints.biggest;
                          var currentUnitCount = unitCount;
                          var currentPage = page;
                          if (measured.isFinite && measured != _viewportSize) {
                            _viewportSize = measured;
                            _updatePageMetrics(
                              context,
                              state.margins,
                              doubleMode: doubleMode,
                              viewportSize: measured,
                            );
                            _rebuildChapterPages();
                            currentUnitCount = _unitCount();
                            currentPage = currentUnitCount == 0
                                ? 0
                                : _pageIndex.clamp(0, currentUnitCount - 1);
                            if (currentUnitCount != unitCount ||
                                currentPage != page) {
                              WidgetsBinding.instance.addPostFrameCallback((_) {
                                if (mounted) setState(() {});
                              });
                            }
                          }
                          return PageSwipeDetector(
                            onSwipe: (forward) => _turnPage(forward: forward),
                            child: Align(
                              alignment: Alignment.topCenter,
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: doubleMode
                                      ? _spreadMaxWidth
                                      : _singleMaxWidth,
                                ),
                                child: Builder(
                                  builder: (context) {
                                    final emptyState = _chapterPages.isEmpty
                                        ? _EmptyChapter(
                                            flaggedOnly: state.flaggedOnly,
                                          )
                                        : null;
                                    final isLastUnit =
                                        currentPage == currentUnitCount - 1;

                                    Widget paragraphAt(PageSlice slice) {
                                      final entry = parsed
                                          .chapters[state.currentChapterIndex]
                                          .imageEntries[slice.paragraph];
                                      final bytes = entry == null
                                          ? null
                                          : parsed.imageBytes[entry];
                                      if (bytes != null) {
                                        // Show the original image inline at its original
                                        // position, fitted to the column width with its
                                        // aspect ratio preserved (no text gestures).
                                        return Image.memory(
                                          bytes is Uint8List
                                              ? bytes
                                              : Uint8List.fromList(bytes),
                                          fit: BoxFit.contain,
                                        );
                                      }
                                      return _ParagraphView(
                                        paragraphId: 'p-${slice.paragraph}',
                                        text:
                                            chapter.paragraphs[slice.paragraph],
                                        from: slice.from,
                                        to: slice.to,
                                        fontSize: state.fontSize,
                                        lineHeight: state.lineHeight,
                                        fontFamily: fontFamily,
                                        onTranslate: _translateParagraph,
                                        onAskAi: _askAi,
                                        onRetranslate: (id) =>
                                            state.retranslateParagraph(
                                              id,
                                              chapter.paragraphs[slice
                                                  .paragraph],
                                            ),
                                      );
                                    }

                                    Widget endNav() => _ChapterEndNav(
                                      hasNext:
                                          index < parsed.chapters.length - 1,
                                      hasPrev: index > 0,
                                      onNext: () => _goToChapter(index + 1),
                                      onPrev: () => _goToChapter(index - 1),
                                    );

                                    final padding = EdgeInsets.fromLTRB(
                                      state.margins,
                                      _pageTop,
                                      state.margins,
                                      _pageBottom,
                                    );

                                    Widget pageColumn(
                                      List<PageSlice> list, {
                                      Widget? end,
                                    }) => Expanded(
                                      child: ClipRect(
                                        child: SingleChildScrollView(
                                          physics:
                                              const NeverScrollableScrollPhysics(),
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            crossAxisAlignment:
                                                CrossAxisAlignment.stretch,
                                            children: [
                                              for (final slice in list)
                                                paragraphAt(slice),
                                              ?end,
                                            ],
                                          ),
                                        ),
                                      ),
                                    );

                                    if (emptyState != null) return emptyState;
                                    if (state.scrollMode == 'scroll') {
                                      // The whole chapter as one continuous,
                                      // vertically scrollable column.
                                      return SingleChildScrollView(
                                        controller: _scrollController,
                                        padding: padding,
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            for (final slice
                                                in _chapterPages.isEmpty
                                                    ? const <PageSlice>[]
                                                    : _chapterPages[0])
                                              paragraphAt(slice),
                                            if (isLastUnit) endNav(),
                                          ],
                                        ),
                                      );
                                    }
                                    if (!doubleMode) {
                                      // One page per window: no vertical scroll,
                                      // overflow is clipped, turning happens via
                                      // swipe / keys / buttons.
                                      return ClipRect(
                                        child: SingleChildScrollView(
                                          controller: _scrollController,
                                          physics:
                                              const NeverScrollableScrollPhysics(),
                                          padding: padding,
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              for (final slice
                                                  in _chapterPages[currentPage])
                                                paragraphAt(slice),
                                              if (isLastUnit) endNav(),
                                            ],
                                          ),
                                        ),
                                      );
                                    }
                                    // Two facing pages filled to fit the window.
                                    // Translated text that grows taller is
                                    // clipped, not scrolled.
                                    return Stack(
                                      children: [
                                        Positioned.fill(
                                          child: Center(
                                            child: VerticalDivider(
                                              width: 1,
                                              indent: _pageTop,
                                              endIndent: _pageTop,
                                              color:
                                                  context.colors.outlineVariant,
                                            ),
                                          ),
                                        ),
                                        Positioned.fill(
                                          child: ClipRect(
                                            child: SingleChildScrollView(
                                              controller: _scrollController,
                                              physics:
                                                  const NeverScrollableScrollPhysics(),
                                              padding: padding,
                                              child: SizedBox(
                                                height:
                                                    _pageMetrics?.size.height ??
                                                    0,
                                                child: Row(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    pageColumn(
                                                      _chapterPages[2 *
                                                          currentPage],
                                                    ),
                                                    const SizedBox(
                                                      width: _spreadGap,
                                                    ),
                                                    pageColumn(
                                                      _chapterPages[2 *
                                                              currentPage +
                                                          1],
                                                      end: isLastUnit
                                                          ? endNav()
                                                          : null,
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    );
                                  },
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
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
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        spacing: 12,
        runSpacing: 12,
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

/// Shown when there is no paragraph to read: an empty chapter, or "flagged
/// only" in a chapter without flags.
class _EmptyChapter extends StatelessWidget {
  final bool flaggedOnly;

  const _EmptyChapter({required this.flaggedOnly});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              flaggedOnly
                  ? 'No flagged paragraphs in this chapter'
                  : 'This chapter has no text',
              textAlign: TextAlign.center,
              style: context.texts.titleMedium,
            ),
            if (flaggedOnly) ...[
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () => context.read<AppState>().setFlaggedOnly(false),
                child: const Text('Show all paragraphs'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// One paragraph of the original text with its translation bubble,
/// loading/error states, tap-to-translate and ask-AI affordances.
class _ParagraphView extends StatelessWidget {
  final String paragraphId;
  final String text;

  /// The sentences to show, when the paragraph is spread over two pages.
  /// What belongs to the whole paragraph (notes, buttons) is on its last part.
  final int from;
  final int? to;
  final double fontSize;
  final double lineHeight;
  final FontFamily fontFamily;
  final void Function(String id, String text) onTranslate;
  final void Function(String passage) onAskAi;
  final Future<void> Function(String id) onRetranslate;

  const _ParagraphView({
    required this.paragraphId,
    required this.text,
    required this.from,
    required this.to,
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
    // While a page translation runs, every remaining paragraph is marked as
    // loading; only the one being translated gets a spinner. A paragraph
    // tapped on its own (no page run) always does.
    final showSpinner =
        isLoading &&
        (!state.translating ||
            state.currentChunkParagraphs.contains(paragraphId));
    final showQueued = isLoading && !showSpinner && state.translating;
    final error = state.errorFor(paragraphId);
    // Sentences appear one by one while the paragraph is being translated.
    final finished = state.chapterTranslations[paragraphId];
    final result = finished ?? state.partialFor(paragraphId);
    // Line by line: the translated sentences, each above its translation,
    // take the place of the paragraph text.
    final pairs = result?.sentences ?? const <SentencePair>[];
    final lineByLine =
        state.bilingualMode == 'interleaved' &&
        (pairs.isNotEmpty || (result == null && showSpinner));
    final isWhole = from == 0 && to == null;
    final isEnd = to == null;
    final sentences = lineByLine || !isWhole
        ? splitSentences(text)
        : const <String>[];
    final end = to ?? max(sentences.length, pairs.length);
    final sourceStyle = TextStyle(
      fontSize: fontSize,
      height: lineHeight,
      fontFamily: fontFamily.families.first,
      fontFamilyFallback: fontFamily.families,
    );
    final streamingText = showSpinner ? state.streamingFor(paragraphId) : null;
    final hasStreaming = streamingText != null && streamingText.isNotEmpty;
    // The two columns already contain the source.
    final sideBySide =
        state.bilingualMode == 'sideBySide' && (result != null || hasStreaming);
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
            if (lineByLine)
              _LineByLine(
                pairs: pairs.take(end).skip(from).toList(),
                remaining: finished != null
                    ? const []
                    : sentences
                          .take(end)
                          .skip(max(from, pairs.length))
                          .toList(),
                // The spinner is with the sentence being translated.
                translating:
                    showSpinner && pairs.length >= from && pairs.length < end,
                // Live SSE deltas: raw text typed out by the model, only a
                // preview — the validated result replaces it when done.
                streamingText: streamingText,
                sourceStyle: sourceStyle,
              )
            else if (!sideBySide)
              _sourceText(
                isWhole ? text : sentences.take(end).skip(from).join(' '),
                sourceStyle,
              ),
            if ((result != null || hasStreaming) && isEnd) ...[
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
              if (state.bilingualMode == 'interleaved' && result != null) ...[
                const SizedBox(height: 10),
                _InterleavedTranslation(
                  result: result,
                  showText: !lineByLine,
                  showNotes: showNotes,
                  fontSize: fontSize,
                  lineHeight: lineHeight,
                  onRetranslate: finished == null
                      ? null
                      : () => onRetranslate(paragraphId),
                ),
              ] else if (state.bilingualMode == 'sideBySide') ...[
                const SizedBox(height: 10),
                _SideBySideTranslation(
                  sourceText: text,
                  result: result,
                  streamingText: streamingText,
                  fontSize: fontSize,
                  lineHeight: lineHeight,
                  fontFamily: fontFamily,
                  showNotes: showNotes,
                  onRetranslate: result == null
                      ? null
                      : () => onRetranslate(paragraphId),
                ),
              ] else if (state.bilingualMode != 'interleaved') ...[
                const SizedBox(height: 10),
                _BoxedTranslation(
                  result: result,
                  streamingText: streamingText,
                  fontSize: fontSize,
                  lineHeight: lineHeight,
                  showNotes: showNotes,
                  onRetranslate: result == null
                      ? null
                      : () => onRetranslate(paragraphId),
                ),
              ],
            ],
            if (showSpinner && !lineByLine && !hasStreaming && isEnd)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: _TranslatingRow(),
              )
            else if (showQueued && isEnd)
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
            if (error != null && !isLoading && isEnd)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  error,
                  style: TextStyle(fontSize: 13, color: scheme.error),
                ),
              ),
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

/// Banner shown above the reader while a page translation is running:
/// paragraph counter, live progress bar, percentage and a cancel action.
class _TranslationBanner extends StatelessWidget {
  const _TranslationBanner({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final done = state.translationDoneParagraphs;
    final total = state.translationTotalParagraphs;
    final fraction = total > 0 ? (done / total).clamp(0.0, 1.0) : null;
    final percent = fraction == null ? null : (fraction * 100).round();
    final scheme = context.colors;
    return Material(
      color: scheme.primaryContainer.withValues(alpha: 0.35),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 8, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation(scheme.primary),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    state.translationProgress ?? 'Translating page…',
                    style: context.texts.bodySmall?.copyWith(
                      color: scheme.onPrimaryContainer,
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (percent != null) ...[
                  const SizedBox(width: 8),
                  Text(
                    '$percent%',
                    style: context.texts.labelMedium?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
                TextButton(
                  onPressed: state.cancelTranslation,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: scheme.error,
                  ),
                  child: const Text('Cancel'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: fraction,
                minHeight: 4,
                backgroundColor: scheme.primary.withValues(alpha: 0.15),
                valueColor: AlwaysStoppedAnimation(scheme.primary),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TranslatingRow extends StatelessWidget {
  const _TranslatingRow();

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    return Row(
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
          style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

/// A paragraph sentence by sentence, each with its translation right below.
/// Sentences not translated yet follow as plain text; the translation of the
/// first of them is what the spinner stands for.
/// A piece of the original text, with word meanings on mouse hover.
Widget _sourceText(String text, TextStyle style) => HoverWords(
  text: text,
  child: SelectableText(text, style: style),
);

class _LineByLine extends StatelessWidget {
  final List<SentencePair> pairs;
  final List<String> remaining;
  final bool translating;
  final TextStyle sourceStyle;

  /// Raw, still-streaming translation for the sentence being translated
  /// (glossary-masked, unvalidated). Shown as a typing preview with a
  /// caret while deltas arrive; null falls back to the spinner row.
  final String? streamingText;

  const _LineByLine({
    required this.pairs,
    required this.remaining,
    required this.translating,
    required this.sourceStyle,
    this.streamingText,
  });

  @override
  Widget build(BuildContext context) {
    final translationStyle = sourceStyle.copyWith(
      fontSize: sourceStyle.fontSize! * 0.95,
      color: context.colors.primary,
    );
    final next = translating && remaining.isNotEmpty ? remaining.first : null;
    final rest = next == null ? remaining : remaining.sublist(1);
    final streaming = translating ? streamingText : null;
    final blocks = <List<Widget>>[
      for (final pair in pairs)
        [
          _sourceText(pair.source, sourceStyle),
          SelectableText(pair.translation, style: translationStyle),
        ],
      if (next != null)
        [
          _sourceText(next, sourceStyle),
          if (streaming != null && streaming.isNotEmpty)
            Text('$streaming▌', style: translationStyle)
          else
            const _TranslatingRow(),
        ],
      if (rest.isNotEmpty) [_sourceText(rest.join(' '), sourceStyle)],
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (i, block) in blocks.indexed) ...[
          if (i > 0) const SizedBox(height: 14),
          for (final (j, line) in block.indexed) ...[
            if (j > 0) const SizedBox(height: 2),
            line,
          ],
        ],
      ],
    );
  }
}

/// What follows the source text in interleaved mode: the translation, unless
/// [_LineByLine] already showed it, then the note and the re-translate button.
class _InterleavedTranslation extends StatelessWidget {
  final TranslationResult result;
  final bool showText;
  final bool showNotes;
  final double fontSize;
  final double lineHeight;
  final Future<void> Function()? onRetranslate;

  const _InterleavedTranslation({
    required this.result,
    required this.showText,
    required this.showNotes,
    required this.fontSize,
    required this.lineHeight,
    required this.onRetranslate,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final note = result.note?.trim() ?? '';
    final hasNote = showNotes && note.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showText)
          SelectableText(
            result.translation,
            style: TextStyle(
              fontSize: fontSize * 0.95,
              height: lineHeight,
              color: scheme.primary,
            ),
          ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (hasNote) ...[
              Icon(
                Icons.lightbulb_outline,
                size: 13,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
            ],
            Expanded(
              child: hasNote
                  ? Text(
                      note,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        fontStyle: FontStyle.italic,
                        color: scheme.onSurfaceVariant,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            if (onRetranslate case final retranslate?)
              _retranslateButton(scheme, retranslate),
          ],
        ),
      ],
    );
  }
}

/// Source and translation as two columns separated by a divider
/// (side-by-side bilingual mode). Intentionally per-paragraph: each page
/// column stays coherent without a page-level split layout.
class _SideBySideTranslation extends StatelessWidget {
  final String sourceText;
  final TranslationResult? result;
  final String? streamingText;
  final double fontSize;
  final double lineHeight;
  final FontFamily fontFamily;
  final bool showNotes;
  final Future<void> Function()? onRetranslate;

  const _SideBySideTranslation({
    required this.sourceText,
    required this.result,
    this.streamingText,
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
    final note = result?.note;
    final hasNote = showNotes && note != null && note.trim().isNotEmpty;
    final hasStreaming = streamingText != null && streamingText!.isNotEmpty;
    final finishedText = result?.translation ?? '';
    final translationStyle = TextStyle(
      fontSize: fontSize * 0.95,
      height: lineHeight,
      color: scheme.onSurfaceVariant,
    );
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
                child: HoverWords(text: sourceText, child: SelectableText(
                  sourceText,
                  style: TextStyle(
                    fontSize: fontSize,
                    height: lineHeight,
                    fontFamily: fontFamily.families.first,
                    fontFamilyFallback: fontFamily.families,
                  ),
                )),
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
                        Icon(
                          Icons.translate_rounded,
                          size: 13,
                          color: scheme.primary,
                        ),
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
                        if (onRetranslate case final retranslate?)
                          _retranslateButton(scheme, retranslate),
                      ],
                    ),
                    const SizedBox(height: 4),
                    if (hasStreaming)
                      Text(
                        finishedText.isEmpty
                            ? '$streamingText▌'
                            : '$finishedText $streamingText▌',
                        style: translationStyle,
                      )
                    else
                      SelectableText(finishedText, style: translationStyle),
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
  final TranslationResult? result;
  final String? streamingText;
  final double fontSize;
  final double lineHeight;
  final bool showNotes;
  final Future<void> Function()? onRetranslate;

  const _BoxedTranslation({
    required this.result,
    this.streamingText,
    required this.fontSize,
    required this.lineHeight,
    required this.showNotes,
    required this.onRetranslate,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;
    final langName = context.read<AppState>().llmConfig.targetLanguageName;
    final note = result?.note;
    final hasNote = showNotes && note != null && note.trim().isNotEmpty;
    final hasStreaming = streamingText != null && streamingText!.isNotEmpty;
    final finishedText = result?.translation ?? '';
    final translationStyle = TextStyle(
      fontSize: fontSize * 0.95,
      height: lineHeight,
    );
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
              if (onRetranslate case final retranslate?)
                _retranslateButton(scheme, retranslate),
            ],
          ),
          const SizedBox(height: 6),
          if (hasStreaming)
            Text(
              finishedText.isEmpty
                  ? '$streamingText▌'
                  : '$finishedText $streamingText▌',
              style: translationStyle,
            )
          else
            SelectableText(finishedText, style: translationStyle),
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
  final VoidCallback onClearTranslations;
  final VoidCallback onRetranslateChapter;
  final VoidCallback onRetryFlaggedQuality;
  final VoidCallback onRetryAllQuality;

  const _ReaderControlsSheet({
    required this.onClearTranslations,
    required this.onRetranslateChapter,
    required this.onRetryFlaggedQuality,
    required this.onRetryAllQuality,
  });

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

    /// A labelled row of choices. The label gives way on narrow phones.
    Widget choiceRow({
      required IconData icon,
      required String label,
      required List<String> values,
      required String selected,
      required ValueChanged<String> onSelected,
      required List<Widget> children,
    }) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        children: [
          Icon(icon, size: 20, color: colors.onSurfaceVariant),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              label,
              style: texts.labelLarge,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 12),
          ToggleButtons(
            isSelected: [for (final v in values) v == selected],
            onPressed: (i) => onSelected(values[i]),
            borderRadius: BorderRadius.circular(10),
            borderColor: colors.outlineVariant,
            color: colors.onSurface,
            fillColor: colors.primary.withValues(alpha: 0.18),
            selectedColor: colors.primary,
            constraints: const BoxConstraints(minHeight: 44, minWidth: 48),
            children: children,
          ),
        ],
      ),
    );

    Widget choice(String label, {TextStyle? style}) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Text(label, style: style),
    );

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.8,
        ),
        child: SingleChildScrollView(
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
                choiceRow(
                  icon: Icons.font_download_rounded,
                  label: 'Font',
                  values: [for (final f in FontFamily.values) f.name],
                  selected: state.fontFamily,
                  onSelected: state.setFontFamily,
                  children: [
                    for (final f in FontFamily.values)
                      choice(
                        f == FontFamily.serif ? 'Serif' : 'Sans',
                        style: TextStyle(
                          fontFamily: f.families.first,
                          fontFamilyFallback: f.families,
                        ),
                      ),
                  ],
                ),
                choiceRow(
                  icon: Icons.palette_rounded,
                  label: 'Theme',
                  values: const ['light', 'dark', 'sepia'],
                  selected: state.readTheme,
                  onSelected: state.setReadTheme,
                  children: [choice('Light'), choice('Dark'), choice('Sepia')],
                ),
                choiceRow(
                  icon: Icons.view_agenda_rounded,
                  label: 'Pages',
                  values: const ['single', 'double'],
                  selected: state.pageView,
                  onSelected: state.setPageView,
                  children: [choice('Single'), choice('Two')],
                ),
                choiceRow(
                  icon: Icons.swap_vert_rounded,
                  label: 'Scroll',
                  values: const ['paged', 'scroll'],
                  selected: state.scrollMode,
                  onSelected: state.setScrollMode,
                  children: [choice('Paged'), choice('Scroll')],
                ),
                choiceRow(
                  icon: Icons.translate_rounded,
                  label: 'Bilingual view',
                  values: const ['interleaved', 'sideBySide', 'off'],
                  selected: state.bilingualMode,
                  onSelected: state.setBilingualMode,
                  children: const [
                    Tooltip(
                      message: 'Line by line',
                      child: Icon(Icons.view_day_outlined, size: 18),
                    ),
                    Tooltip(
                      message: 'Side by side',
                      child: Icon(Icons.view_column_outlined, size: 18),
                    ),
                    Tooltip(
                      message: 'Translation card',
                      child: Icon(Icons.crop_16_9_rounded, size: 18),
                    ),
                  ],
                ),
                const Divider(height: 28),
                choiceRow(
                  icon: Icons.menu_book_rounded,
                  label: 'Book type',
                  values: [for (final k in BookKind.values) k.name],
                  selected: state.bookKind.name,
                  onSelected: (v) =>
                      state.setBookKind(BookKind.values.byName(v)),
                  children: const [
                    Tooltip(
                      message: 'Fiction: novels, stories, essays',
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14),
                        child: Text('ရသ'),
                      ),
                    ),
                    Tooltip(
                      message: 'Non-fiction: textbooks, science, history',
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14),
                        child: Text('သုတ'),
                      ),
                    ),
                  ],
                ),
                const TranslationStyleOptions(),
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
                const Divider(height: 28),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Save translations'),
                  subtitle: const Text(
                    'Off: new translations are gone when you leave the chapter',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  value: state.saveTranslations,
                  onChanged: state.setSaveTranslations,
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Clear translations…'),
                  subtitle: const Text(
                    'This page, this chapter or the whole book',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  trailing: const Icon(Icons.delete_outline_rounded),
                  onTap: onClearTranslations,
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Retranslate chapter…'),
                  subtitle: const Text(
                    'Run the whole chapter through the translator again',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  trailing: const Icon(Icons.refresh_rounded),
                  onTap: onRetranslateChapter,
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Retry flagged translations'),
                  subtitle: const Text(
                    'Translate flagged paragraphs again and keep only the '
                    'better result',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  trailing: const Icon(Icons.auto_fix_high_rounded),
                  onTap: onRetryFlaggedQuality,
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Retry all translations'),
                  subtitle: const Text(
                    'Translate every paragraph again and keep only the '
                    'better result',
                    style: TextStyle(fontSize: 12.5),
                  ),
                  trailing: const Icon(Icons.autorenew_rounded),
                  onTap: onRetryAllQuality,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
