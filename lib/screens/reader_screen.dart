import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/models.dart';
import '../services/llm_client.dart';
import '../state/app_state.dart';
import 'settings_screen.dart';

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

  @override
  void initState() {
    super.initState();
    final state = context.read<AppState>();
    if (state.currentBook?.id != widget.book.id) {
      state.openBook(widget.book);
    }
    _ensureChapterTranslations();
    // Watch for async parsing completion and chapter changes.
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureChapterTranslations());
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
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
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
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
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
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Ask AI about this passage'),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  passage,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontStyle: FontStyle.italic),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  enabled: !asking,
                  decoration: const InputDecoration(
                    hintText: 'e.g. Explain this metaphor',
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (q) => q.trim().isEmpty ? null : ask(setDialogState),
                ),
                if (asking)
                  const Padding(
                    padding: EdgeInsets.only(top: 12),
                    child: Center(child: CircularProgressIndicator()),
                  ),
                if (answer != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: SelectableText(answer!),
                  ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: asking ? null : () => Navigator.of(dialogContext).pop(),
              child: const Text('Close'),
            ),
            FilledButton(
              onPressed: asking ? null : () => ask(setDialogState),
              child: const Text('Ask'),
            ),
          ],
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
            Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const SettingsScreen()),
            );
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
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'Contents',
                style: Theme.of(sheetContext).textTheme.titleLarge,
              ),
            ),
            for (var i = 0; i < parsed.chapters.length; i++)
              ListTile(
                selected: i == state.currentChapterIndex,
                leading: Text('${i + 1}'),
                title: Text(parsed.chapters[i].title),
                subtitle: Text('${parsed.chapters[i].paragraphCount} paragraphs'),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  _goToChapter(i);
                },
              ),
          ],
        ),
      ),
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
          WidgetsBinding.instance.addPostFrameCallback((_) => state.openBook(widget.book));
          return const Scaffold(body: Center(child: CircularProgressIndicator()));
        }

        if (state.parsing || (state.parsedBook == null && state.parseError == null)) {
          return Scaffold(
            appBar: AppBar(title: Text(widget.book.title)),
            body: const Center(child: CircularProgressIndicator()),
          );
        }

        final error = state.parseError;
        if (error != null) {
          return Scaffold(
            appBar: AppBar(title: Text(widget.book.title)),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.error_outline, size: 48, color: Theme.of(context).colorScheme.error),
                    const SizedBox(height: 12),
                    Text('Could not open this book',
                        style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 8),
                    Text(error, textAlign: TextAlign.center),
                  ],
                ),
              ),
            ),
          );
        }

        final parsed = state.parsedBook!;
        final index = state.currentChapterIndex.clamp(0, parsed.chapters.length - 1);
        final chapter = parsed.chapters[index];
        final fontFamily =
            state.fontFamily == 'serif' ? FontFamily.serif : FontFamily.sans;

        return Scaffold(
          appBar: AppBar(
            title: Text(chapter.title, overflow: TextOverflow.ellipsis),
            actions: [
              IconButton(
                tooltip: 'Auto-translate chapter',
                icon: const Icon(Icons.translate),
                onPressed: _translateChapter,
              ),
              IconButton(
                tooltip: 'Reader settings',
                icon: const Icon(Icons.text_fields),
                onPressed: _showReaderControls,
              ),
              IconButton(
                tooltip: 'Table of contents',
                icon: const Icon(Icons.list),
                onPressed: _showTableOfContents,
              ),
            ],
          ),
          bottomNavigationBar: SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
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
                    icon: const Icon(Icons.chevron_left),
                    label: const Text('Previous'),
                  ),
                  Text(
                    '${index + 1} / ${parsed.chapters.length}',
                    style: Theme.of(context).textTheme.labelMedium,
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
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
            ),
          ),
          body: ListView.builder(
            controller: _scrollController,
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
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
      padding: const EdgeInsets.only(top: 24),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          TextButton(onPressed: hasPrev ? onPrev : null, child: const Text('← Previous chapter')),
          TextButton(onPressed: hasNext ? onNext : null, child: const Text('Next chapter →')),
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
    final scheme = Theme.of(context).colorScheme;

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
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Row(
                  children: [
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 8),
                    Text('Translating…'),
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
                  border: Border.all(color: scheme.primary.withValues(alpha: 0.3)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.translate, size: 14, color: scheme.primary),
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
                      style: TextStyle(fontSize: fontSize * 0.95, height: lineHeight),
                    ),
                    if (showNotes &&
                        result.note != null &&
                        result.note!.trim().isNotEmpty) ...[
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
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Reading', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 16),
            Row(
              children: [
                const Icon(Icons.format_size),
                Expanded(
                  child: Slider(
                    value: state.fontSize.clamp(14, 28),
                    min: 14,
                    max: 28,
                    divisions: 14,
                    label: state.fontSize.toStringAsFixed(0),
                    onChanged: (v) => state.setFontSize(v),
                  ),
                ),
                Text('${state.fontSize.toStringAsFixed(0)} pt'),
              ],
            ),
            Row(
              children: [
                const Icon(Icons.space_bar),
                Expanded(
                  child: Slider(
                    value: state.lineHeight.clamp(1.2, 2.2),
                    min: 1.2,
                    max: 2.2,
                    divisions: 10,
                    label: state.lineHeight.toStringAsFixed(1),
                    onChanged: (v) => state.setLineHeight(v),
                  ),
                ),
                Text(state.lineHeight.toStringAsFixed(1)),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                const Text('Font'),
                const SizedBox(width: 16),
                ToggleButtons(
                  isSelected: [
                    state.fontFamily == 'serif',
                    state.fontFamily == 'sans',
                  ],
                  onPressed: (i) =>
                      state.setFontFamily(i == 0 ? 'serif' : 'sans'),
                  children: const [
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: 16),
                      child: Text('Serif', style: TextStyle(fontFamily: 'serif')),
                    ),
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: 16),
                      child: Text('Sans'),
                    ),
                  ],
                ),
              ],
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Show AI notes'),
              subtitle: const Text('Short grammar / word notes under translations'),
              value: state.showNotes,
              onChanged: state.setShowNotes,
            ),
          ],
        ),
      ),
    );
  }
}
