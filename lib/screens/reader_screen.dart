import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show KeyEvent, KeyDownEvent, KeyRepeatEvent, LogicalKeyboardKey;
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
  final scheme = ColorScheme.fromSeed(seedColor: seed, brightness: Brightness.light)
      .copyWith(surface: paper, onSurface: const Color(0xFF5B4636));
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

  // True once the initial openBook() has produced a parsed book so we can
  // restore cached translations for chapter 0.
  bool _initialLoadDone = false;
  int _lastChapterIndex = -1;

  // Scroll position within the current chapter, 0..1, used for the
  // overall reading-progress bar under the app bar.
  double _scrollFraction = 0.0;

  @override
  void initState() {
    super.initState();
    final state = context.read<AppState>();
    if (state.currentBook?.id != widget.book.id) {
      state.openBook(widget.book);
    }
    _ensureChapterTranslations();
    _scrollController.addListener(_onScroll);
    // Watch for async parsing completion and chapter changes.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _ensureChapterTranslations(),
    );
  }

  void _onScroll() {
    final position = _scrollController.position;
    final max = position.maxScrollExtent;
    final fraction = max <= 0 ? 0.0 : position.pixels / max;
    // Throttle: rebuilding the whole chapter list on every pixel is wasteful.
    if ((fraction - _scrollFraction).abs() > 0.005) {
      setState(() => _scrollFraction = fraction);
    }
  }

  @override
  void dispose() {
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
      state.loadChapterTranslations(parsed, index);
    } else if (index != _lastChapterIndex) {
      state.loadChapterTranslations(parsed, index);
    }
    _lastChapterIndex = index;
  }

  void _scrollToTop() {
    setState(() => _scrollFraction = 0.0);
    if (_scrollController.hasClients) {
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    }
  }

  void _goToChapter(int index) {
    final state = context.read<AppState>();
    state.goToChapter(index);
    _ensureChapterTranslations();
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
    } on LlmException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      // Errors surface inline per paragraph.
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
                // chapter's scroll fraction. Hidden at rest (chapter 0,
                // top of book) to avoid a stray line.
                preferredSize: const Size.fromHeight(2),
                child: Builder(
                  builder: (context) {
                    final progress = (index + _scrollFraction) /
                        parsed.chapters.length;
                    if (progress <= 0.001) return const SizedBox(height: 2);
                    return LinearProgressIndicator(
                      value: progress.clamp(0.0, 1.0),
                      minHeight: 2,
                      backgroundColor: Colors.transparent,
                      valueColor: AlwaysStoppedAnimation(context.colors.primary),
                    );
                  },
                ),
              ),
              title: Text(chapter.title, overflow: TextOverflow.ellipsis),
              actions: [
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
                          ? () {
                              state.previousChapter();
                              _ensureChapterTranslations();
                              _scrollToTop();
                            }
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
                        '${index + 1} / ${parsed.chapters.length}',
                        style: context.texts.labelMedium,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: index < parsed.chapters.length - 1
                          ? () {
                              state.nextChapter();
                              _ensureChapterTranslations();
                              _scrollToTop();
                            }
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
                constraints: const BoxConstraints(maxWidth: 720),
                child: ListView.builder(
              controller: _scrollController,
              padding: EdgeInsets.fromLTRB(state.margins, 16, state.margins, 24),
              itemCount: chapter.paragraphs.length + 1,
              itemBuilder: (context, i) {
                if (i == chapter.paragraphs.length) {
                  return _ChapterEndNav(
                    hasNext: index < parsed.chapters.length - 1,
                    hasPrev: index > 0,
                    onNext: () {
                      state.nextChapter();
                      _ensureChapterTranslations();
                      _scrollToTop();
                    },
                    onPrev: () {
                      state.previousChapter();
                      _ensureChapterTranslations();
                      _scrollToTop();
                    },
                  );
                }
                return _ParagraphView(
                  paragraphId: 'p-$i',
                  text: chapter.paragraphs[i],
                  fontSize: state.fontSize,
                  lineHeight: state.lineHeight,
                  fontFamily: fontFamily,
                  onTranslate: _translateParagraph,
                  onAskAi: _askAi,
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

  const _ParagraphView({
    required this.paragraphId,
    required this.text,
    required this.fontSize,
    required this.lineHeight,
    required this.fontFamily,
    required this.onTranslate,
    required this.onAskAi,
  });

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final isLoading = state.loadingParagraphs.contains(paragraphId);
    final error = state.errorFor(paragraphId);
    final result = state.chapterTranslations[paragraphId];
    final showNotes = state.showNotes;
    final scheme = context.colors;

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
            if (isLoading)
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
              ),
            if (error != null && !isLoading)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  error,
                  style: TextStyle(fontSize: 13, color: scheme.error),
                ),
              ),
            if (result != null)
              Container(
                margin: const EdgeInsets.only(top: 10),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.primaryContainer.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: scheme.primary.withValues(alpha: 0.3),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.translate_rounded,
                          size: 14,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          state.llmConfig.targetLanguageName,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: scheme.primary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    SelectableText(
                      result.translation,
                      style: TextStyle(
                        fontSize: fontSize * 0.95,
                        height: lineHeight,
                      ),
                    ),
                    if (showNotes &&
                        result.note != null &&
                        result.note!.trim().isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest.withValues(
                            alpha: 0.5,
                          ),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(Icons.lightbulb_outline, size: 14),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                result.note!,
                                style: const TextStyle(fontSize: 12.5),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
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
          ],
        ),
      ),
    );
  }
}
