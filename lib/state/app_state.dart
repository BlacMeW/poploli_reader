import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:flutter/foundation.dart';

import '../models/models.dart';
import '../services/book_memory.dart';
import '../services/book_parser.dart';
import '../services/glossary.dart';
import '../services/glossary_suggest.dart' as glossary_suggest;
import '../services/llm_client.dart';
import '../services/sentence_splitter.dart';
import '../services/settings_repository.dart';
import '../services/style_rules.dart';
import '../services/translation_validators.dart';
import '../services/word_list.dart';

/// One paragraph being translated sentence by sentence.
class _PartialTranslation {
  _PartialTranslation(this.sources, Glossary glossary)
    : masked = [for (final s in sources) glossary.mask(s)];

  final List<String> sources;

  /// [sources] as the model sees them, with glossary terms as tokens.
  final List<MaskedText> masked;

  /// The replies so far, still masked: one for each of the first sources.
  final List<TranslationResult> replies = [];

  List<SentencePair> get pairs => [
    for (var i = 0; i < replies.length; i++)
      (
        source: sources[i],
        translation: Glossary.unmask(
          replies[i].translation.trim(),
          masked[i].terms,
        ),
      ),
  ];
}

/// App-wide state: library, current book, reader settings, AI config.
class AppState extends ChangeNotifier {
  final SettingsRepository repo;
  final LlmClient llm;

  AppState({required this.repo, required this.llm});

  // ------------------------------------------------------------- library ---

  List<Book> _books = [];
  List<Book> get books => List.unmodifiable(_books);
  bool _libraryLoaded = false;
  bool get libraryLoaded => _libraryLoaded;

  Future<void> loadLibrary() async {
    _books = await repo.loadBooks();
    _libraryLoaded = true;
    notifyListeners();
  }

  /// Book formats we can parse. Anything else is rejected before copying,
  /// so unsupported files never linger in the staged books directory.
  static const Set<String> _supportedExtensions = {'.epub', '.txt', '.md'};

  Future<Book?> addBookFile(String filePath) async {
    final ext = p.extension(filePath).toLowerCase();
    if (!_supportedExtensions.contains(ext)) {
      throw BookParseException(
        'Unsupported format "$ext". This reader supports EPUB, TXT and MD files.',
      );
    }
    try {
      // The app is sandboxed. file_picker returns a plain path but never
      // grants a security-scoped read for Dart file IO, so we copy the
      // picked file into our own container and work with that copy.
      final stagedPath = await _stageBookFile(filePath);
      final parsed = await BookParser.parse(stagedPath);
      final lower = stagedPath.toLowerCase();
      final book = Book(
        id: DateTime.now().microsecondsSinceEpoch.toString(),
        title: parsed.title,
        author: parsed.author,
        filePath: stagedPath,
        format: lower.endsWith('.epub') ? BookFormat.epub : BookFormat.txt,
        addedAt: DateTime.now(),
      );
      _books = [..._books, book];
      await repo.saveBooks(_books);
      notifyListeners();
      return book;
    } on BookParseException {
      rethrow;
    }
  }

  /// Copies [filePath] into `Application Support/books` and returns the
  /// staged path. Avoids clobbering an earlier import of the same name.
  Future<String> _stageBookFile(String filePath) async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory(p.join(support.path, 'books'));
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    final base = p.basenameWithoutExtension(filePath);
    final ext = p.extension(filePath);
    var staged = p.join(dir.path, p.basename(filePath));
    if (File(staged).existsSync()) {
      final suffix = '_${DateTime.now().microsecondsSinceEpoch}';
      staged = p.join(dir.path, '$base$suffix$ext');
    }
    await File(filePath).copy(staged);
    return staged;
  }

  /// Ensures [path] points at a file we can actually open.
  ///
  /// Books imported before the staging fix store paths outside the app
  /// container, which macOS denies at open time (Operation not permitted).
  /// If such a path is missing *from our view* but the user still has the
  /// original on disk, we copy it into the container now. If a staged
  /// copy with the same name exists, it is preferred. Returns the path to
  /// use for parsing.
  Future<String> _resolveBookPath(String path) async {
    final support = await getApplicationSupportDirectory();
    final booksDir = p.join(support.path, 'books');
    final basename = p.basename(path);

    // Already inside the container: nothing to do. Use plain absolute
    // paths (canonicalize throws on nonexistent files).
    final absPath = p.absolute(path);
    if (p.equals(absPath, booksDir) || p.isWithin(booksDir, absPath)) {
      return path;
    }

    // A staged copy with the same name exists -> prefer it.
    final candidate = p.join(booksDir, basename);
    if (File(candidate).existsSync()) return candidate;

    // Legacy outside-container path we cannot read (sandbox). Try to
    // salvage it by copying; if that fails, tell the user to re-import.
    try {
      await _stageBookFile(path);
    } catch (_) {
      throw BookParseException(
        'The original file is no longer accessible ($basename). '
        'Please re-import it.',
      );
    }
    return candidate;
  }

  Future<void> deleteBook(String id) async {
    _books = _books.where((b) => b.id != id).toList();
    await repo.removeBook(id);
    notifyListeners();
  }

  Future<void> updateProgress(String id, double progress) async {
    final idx = _books.indexWhere((b) => b.id == id);
    if (idx < 0) return;
    _books[idx] = _books[idx].copyWith(lastReadProgress: progress.clamp(0, 1));
    await repo.saveBooks(_books);
    // No notifyListeners: progress updates are frequent.
  }

  // ---------------------------------------------------------------- reader ---

  Book? _currentBook;
  Book? get currentBook => _currentBook;

  ParsedBook? _parsedBook;
  ParsedBook? get parsedBook => _parsedBook;

  int _currentChapterIndex = 0;
  int get currentChapterIndex => _currentChapterIndex;

  /// Id of the chapter whose translations are loaded in [_chapterTranslations].
  String? _currentChapterId;

  bool _parsing = false;
  bool get parsing => _parsing;

  String? _parseError;
  String? get parseError => _parseError;

  Future<void> openBook(Book book) async {
    // A run of the previously open book must not write into this one.
    _endRun();
    _chapterTranslations = {};
    _partials.clear();
    _parsing = true;
    _parseError = null;
    _currentBook = book;
    notifyListeners();
    try {
      // Books imported before the sandbox staging fix may point outside
      // the container; resolve (and repair) the path before parsing.
      final resolvedPath = await _resolveBookPath(book.filePath);
      _parsedBook = await BookParser.parse(resolvedPath);
      if (!p.equals(resolvedPath, book.filePath)) {
        // Persist the repaired path so future opens skip the fix-up.
        final repaired = book.copyWith(filePath: resolvedPath);
        final idx = _books.indexWhere((b) => b.id == book.id);
        if (idx >= 0) {
          _books[idx] = repaired;
          await repo.saveBooks(_books);
        }
        _currentBook = repaired;
      }
      final chapters = _parsedBook!.chapters;
      // Restore the last-read chapter from the persisted progress (0..1).
      _currentChapterIndex = chapters.isEmpty
          ? 0
          : (book.lastReadProgress * chapters.length).floor().clamp(
              0,
              chapters.length - 1,
            );
      // Per-book translation extras: glossary masking rules and reading notes.
      _glossary = await repo.loadGlossary(book.id);
      _notes = await repo.loadNotes(book.id);
      _bookKinds[book.id] = _bookKind = await repo.loadBookKind(book.id);
    } catch (e) {
      _parseError = e is BookParseException ? e.message : e.toString();
      _parsedBook = null;
    }
    _parsing = false;
    notifyListeners();
  }

  void closeBook() {
    _endRun();
    // Persist the current position before dropping the parsed book.
    final book = _currentBook;
    final parsed = _parsedBook;
    if (book != null && parsed != null) {
      updateProgress(
        book.id,
        parsed.chapters.isEmpty
            ? 0
            : _currentChapterIndex / parsed.chapters.length,
      );
    }
    _currentBook = null;
    _parsedBook = null;
    _parseError = null;
    _currentChapterIndex = 0;
    // Drop per-book translation state so the next book starts clean.
    _glossary = Glossary.empty;
    _notes = '';
    _chapterTranslations = {};
    _partials.clear();
    _flaggedParagraphs = <String>{};
    _paragraphIssues.clear();
    _paragraphErrors.clear();
    _loadingParagraphs.clear();
    _currentChapterId = null;
    notifyListeners();
  }

  void goToChapter(int index) {
    final book = _parsedBook;
    if (book == null || index < 0 || index >= book.chapters.length) return;
    _currentChapterIndex = index;
    final b = _currentBook;
    if (b != null) {
      updateProgress(
        b.id,
        book.chapters.isEmpty ? 0 : index / book.chapters.length,
      );
    }
    notifyListeners();
  }

  void nextChapter() {
    final book = _parsedBook;
    if (book == null) return;
    if (_currentChapterIndex < book.chapters.length - 1) {
      goToChapter(_currentChapterIndex + 1);
    }
  }

  void previousChapter() {
    if (_currentChapterIndex > 0) goToChapter(_currentChapterIndex - 1);
  }

  // ------------------------------------------------------------------ llm ---

  LlmConfig _llmConfig = const LlmConfig(
    baseUrl: 'https://api.openai.com/v1',
    apiKey: '',
    model: 'gpt-4o-mini',
    targetLanguageName: 'Vietnamese',
  );
  LlmConfig get llmConfig => _llmConfig;

  bool get aiConfigured => _llmConfig.isConfigured;

  Future<void> loadLlmConfig() async {
    _llmConfig = await repo.loadLlmConfig();
    notifyListeners();
  }

  Future<void> saveLlmConfig(LlmConfig config) async {
    final before = translationVariant;
    _llmConfig = config;
    _partials.clear();
    await repo.saveLlmConfig(config);
    await _variantChanged(before);
  }

  // -------------------------------------------------------------- reader ---

  bool _autoTranslate = false;
  bool get autoTranslate => _autoTranslate;

  bool _saveTranslations = true;

  /// Whether translations are kept on this device. When off, they last until
  /// the chapter is left; ones saved earlier are still shown.
  bool get saveTranslations => _saveTranslations;

  Future<void> setSaveTranslations(bool v) async {
    _saveTranslations = v;
    await repo.saveSaveTranslations(v);
    // Turned on: keep what is on screen too.
    if (v && _chapterTranslations.isNotEmpty) {
      await _cacheChapter();
      await _persistFlags();
    }
    notifyListeners();
  }

  bool _showNotes = true;
  bool get showNotes => _showNotes;

  double _fontSize = 18;
  double get fontSize => _fontSize;

  double _lineHeight = 1.6;
  double get lineHeight => _lineHeight;

  String _fontFamily = 'serif';
  String get fontFamily => _fontFamily;

  String _readTheme = 'dark';
  String get readTheme => _readTheme;

  double _margins = 20.0;
  double get margins => _margins;

  String _pageView = 'single';
  String get pageView => _pageView;

  String _scrollMode = 'paged';
  String get scrollMode => _scrollMode;

  Future<void> loadReaderPrefs() async {
    _autoTranslate = await repo.loadAutoTranslate();
    _showNotes = await repo.loadShowNotes();
    _saveTranslations = await repo.loadSaveTranslations();
    _fontSize = await repo.loadFontSize();
    _lineHeight = await repo.loadLineHeight();
    _fontFamily = await repo.loadFontFamily();
    _readTheme = await repo.loadReadTheme();
    _margins = await repo.loadMargins();
    _pageView = await repo.loadPageView();
    _scrollMode = await repo.loadScrollMode();
    _bilingualMode = await repo.loadBilingualMode();
    _style = await repo.loadTranslationStyle();
    notifyListeners();
  }

  Future<void> setAutoTranslate(bool v) async {
    _autoTranslate = v;
    await repo.saveAutoTranslate(v);
    notifyListeners();
  }

  Future<void> setShowNotes(bool v) async {
    _showNotes = v;
    await repo.saveShowNotes(v);
    notifyListeners();
  }

  Future<void> setFontSize(double v) async {
    _fontSize = v;
    await repo.saveFontSize(v);
    notifyListeners();
  }

  Future<void> setLineHeight(double v) async {
    _lineHeight = v;
    await repo.saveLineHeight(v);
    notifyListeners();
  }

  Future<void> setFontFamily(String v) async {
    _fontFamily = v;
    await repo.saveFontFamily(v);
    notifyListeners();
  }

  Future<void> setReadTheme(String v) async {
    _readTheme = v;
    await repo.saveReadTheme(v);
    notifyListeners();
  }

  Future<void> setMargins(double v) async {
    _margins = v;
    await repo.saveMargins(v);
    notifyListeners();
  }

  Future<void> setPageView(String v) async {
    _pageView = v;
    await repo.savePageView(v);
    notifyListeners();
  }

  Future<void> setScrollMode(String v) async {
    _scrollMode = v;
    await repo.saveScrollMode(v);
    notifyListeners();
  }

  /// 'interleaved' shows every sentence with its translation right below it;
  /// 'sideBySide' shows the original and the translation in two columns;
  /// 'off' shows the translation in a card under the paragraph.
  Future<void> setBilingualMode(String v) async {
    _bilingualMode = v;
    await repo.saveBilingualMode(v);
    notifyListeners();
  }

  // ------------------------------------------------------------ translations

  /// Translations for the currently open chapter, keyed by paragraph id.
  Map<String, TranslationResult> _chapterTranslations = {};
  Map<String, TranslationResult> get chapterTranslations =>
      Map.unmodifiable(_chapterTranslations);

  /// Paragraphs whose sentences are not all translated yet. Kept when a run
  /// stops, so coming back to the page continues at the next sentence.
  final Map<String, _PartialTranslation> _partials = {};

  /// The sentences translated so far of an unfinished paragraph, for display.
  TranslationResult? partialFor(String paragraphId) {
    final partial = _partials[paragraphId];
    if (partial == null || partial.replies.isEmpty) return null;
    return _assemble(paragraphId, partial);
  }

  final Set<String> _loadingParagraphs = {};
  Set<String> get loadingParagraphs => Set.unmodifiable(_loadingParagraphs);

  /// Live streaming-translation state: while the AI types out one sentence the
  /// raw (still masked) text accumulates per paragraph id so the reader can
  /// show concurrent typewriter previews.
  final Map<String, String> _streamingTranslations = {};
  String? streamingFor(String paragraphId) =>
      _streamingTranslations[paragraphId];

  /// Keeps the typed preview smooth without flooding the widget tree: at most
  /// one rebuild per [kStreamNotifyInterval].
  static const Duration kStreamNotifyInterval = Duration(milliseconds: 120);
  DateTime? _lastStreamNotify;

  final Map<String, String> _paragraphErrors = {};
  String? errorFor(String paragraphId) => _paragraphErrors[paragraphId];

  /// True while [translatePage] is running.
  bool _translating = false;
  bool get translating => _translating;

  /// Human-readable progress line, e.g. "Translating 2/5…".
  String? _translationProgress;
  String? get translationProgress => _translationProgress;

  /// Paragraph-level progress for the running page translation.
  int _translationDoneParagraphs = 0;
  int _translationTotalParagraphs = 0;

  /// Paragraph ids currently being translated by a worker thread (shown
  /// with a spinner); the remaining pending paragraphs show a calm "queued"
  /// marker so parallel progress is visible in the reading flow.
  Set<String> _currentChunkParagraphs = const <String>{};
  Set<String> get currentChunkParagraphs => _currentChunkParagraphs;

  /// Glossary masking rules for the current book (client-side substitution).
  Glossary _glossary = Glossary.empty;
  Glossary get glossary => _glossary;

  /// Paragraph ids the validator flagged in the current chapter, persisted
  /// per chapter so they survive reloads.
  Set<String> _flaggedParagraphs = <String>{};
  Set<String> get flaggedParagraphs => Set.unmodifiable(_flaggedParagraphs);

  /// Validator issues per flagged paragraph id (for showing the reason).
  final Map<String, List<Issue>> _paragraphIssues = <String, List<Issue>>{};
  List<Issue> issuesFor(String paragraphId) =>
      _paragraphIssues[paragraphId] ?? const [];

  /// Automatic second chances used per paragraph. The validator can flag an
  /// empty/untranslated/repetitive result; such paragraphs get exactly one
  /// automatic re-translation with an augmented prompt. Manual retries stay
  /// unlimited — this counter only caps the *automatic* retry.
  final Map<String, int> _autoRetries = <String, int>{};

  /// Manual retry count per paragraph. Caps at [kMaxManualRetries] so a
  /// paragraph that keeps failing cannot be retried forever.
  final Map<String, int> _manualRetries = <String, int>{};
  static const int kMaxManualRetries = 3;

  /// Quality score per paragraph (0-100). Computed from validation issues.
  final Map<String, int> _qualityScores = <String, int>{};
  int? qualityScoreFor(String paragraphId) => _qualityScores[paragraphId];

  /// When true, bilingual view hides paragraphs without a flag.
  bool _flaggedOnly = false;
  bool get flaggedOnly => _flaggedOnly;
  void setFlaggedOnly(bool v) {
    _flaggedOnly = v;
    notifyListeners();
  }

  /// Signature of the glossary mixed into cache keys: editing a glossary
  /// entry invalidates previously cached translations automatically.
  String get _glossarySig => _glossary.isEmpty
      ? ''
      : _glossary.toJson().toString().hashCode.toString();

  /// Per-book AI-drafted reading notes.
  String _notes = '';
  String get notes => _notes;
  bool get hasNotes => _notes.trim().isNotEmpty;

  bool _draftingNotes = false;
  bool get draftingNotes => _draftingNotes;

  /// Bilingual mode: 'off' | 'interleaved' | 'sideBySide'.
  String _bilingualMode = 'interleaved';
  String get bilingualMode => _bilingualMode;
  bool get bilingualOff => _bilingualMode == 'off';

  /// Replace the glossary of the current book.
  Future<void> saveGlossary(Glossary g) async {
    final before = translationVariant;
    _glossary = g;
    final book = _currentBook;
    if (book != null) await repo.saveGlossary(book.id, g);
    await _variantChanged(before);
  }

  /// Persist (or clear) the book's reading notes.
  Future<void> saveNotes(String v) async {
    _notes = v;
    final book = _currentBook;
    if (book != null) await repo.saveNotes(book.id, v);
    notifyListeners();
  }

  /// Whether the open book is ရသ (fiction) or သုတ (non-fiction).
  BookKind _bookKind = BookKind.fiction;
  BookKind get bookKind => _bookKind;

  /// Book types of all books, so the library can show them without reading
  /// preferences on every build. Filled lazily via [bookKindOf].
  final Map<String, BookKind> _bookKinds = {};

  /// The persisted book type of [bookId] (ရသ or သုတ); cached after the read.
  Future<BookKind> bookKindOf(String bookId) async =>
      _bookKinds[bookId] ??= await repo.loadBookKind(bookId);

  /// Sets the book type of [book] from the library. Persists even when the
  /// book is not open; if it is the open book, its translations change too.
  Future<void> setBookKindFor(Book book, BookKind kind) async {
    _bookKinds[book.id] = kind;
    await repo.saveBookKind(book.id, kind);
    if (book.id == _currentBook?.id) {
      await setBookKind(kind);
    } else {
      notifyListeners();
    }
  }

  TranslationStyle _style = const TranslationStyle();
  TranslationStyle get translationStyle => _style;

  Future<void> setBookKind(BookKind kind) async {
    final before = translationVariant;
    _bookKind = kind;
    final book = _currentBook;
    if (book != null) await repo.saveBookKind(book.id, kind);
    await _variantChanged(before);
  }

  Future<void> setTranslationStyle(TranslationStyle style) async {
    final before = translationVariant;
    _style = style;
    await repo.saveTranslationStyle(style);
    await _variantChanged(before);
  }

  /// Everything that gives a chapter a different set of translations. Each
  /// value has its own cache, so switching back brings the old ones back.
  String get translationVariant =>
      '${_llmConfig.targetLanguageName}|${_llmConfig.model}|$_cacheVariant';

  String get _cacheVariant => [
    _glossarySig,
    _style.signature(_bookKind),
  ].where((s) => s.isNotEmpty).join('.');

  /// Shows the open chapter's translations for the new variant, if it is no
  /// longer [before]: the old ones must not be saved under the new key.
  Future<void> _variantChanged(String before) async {
    final book = _parsedBook;
    if (translationVariant != before) {
      _endRun();
      _partials.clear();
      if (book != null && _currentChapterId != null) {
        await loadChapterTranslations(book, _currentChapterIndex);
      }
    }
    notifyListeners();
  }

  /// The provider settings with the open book's style rules.
  LlmConfig get _requestConfig => _llmConfig.copyWith(
    styleRules: styleRulesFor(_llmConfig.targetLanguageName, _bookKind, _style),
  );

  int get translationDoneParagraphs => _translationDoneParagraphs;
  int get translationTotalParagraphs => _translationTotalParagraphs;

  /// Identifies the current page run. Bumping it makes an older run stop at
  /// its next step without touching the state of the run that replaced it.
  int _runId = 0;

  /// Paragraph ids the current page run marked as loading.
  Set<String> _runParagraphs = const <String>{};

  /// Stop the running page translation right away, so the page the reader
  /// turned to can start. The request already sent cannot be recalled; its
  /// paragraph is still kept when it arrives while the chapter is open.
  void cancelTranslation() {
    if (!_translating) return;
    _endRun();
    notifyListeners();
  }

  void _endRun() {
    _runId++;
    _loadingParagraphs.removeAll(_runParagraphs);
    _runParagraphs = const <String>{};
    _currentChunkParagraphs = const <String>{};
    _streamingTranslations.clear();
    _lastStreamNotify = null;
    _translationProgress = null;
    _translationDoneParagraphs = 0;
    _translationTotalParagraphs = 0;
    _translating = false;
  }

  /// Translate one paragraph, sentence by sentence. Throws [LlmException]
  /// when a sentence fails.
  Future<void> translateParagraph(String paragraphId, String text) async {
    // Paragraph ids repeat in every chapter, so a reply that arrives after
    // the chapter changed must not be stored. Each load makes a new map.
    final chapterMap = _chapterTranslations;
    final book = _parsedBook;
    final chapter = book != null && _currentChapterIndex < book.chapters.length
        ? book.chapters[_currentChapterIndex]
        : null;
    _loadingParagraphs.add(paragraphId);
    _paragraphErrors.remove(paragraphId);
    notifyListeners();
    try {
      final done = await _translateSentences(
        paragraphId,
        text,
        chapter?.paragraphs ?? const [],
      );
      if (done) await _cacheChapter();
    } catch (e) {
      if (identical(chapterMap, _chapterTranslations)) {
        _paragraphErrors[paragraphId] = e.toString();
      }
      rethrow;
    } finally {
      if (identical(chapterMap, _chapterTranslations)) {
        _loadingParagraphs.remove(paragraphId);
        _streamingTranslations.remove(paragraphId);
        notifyListeners();
      }
    }
  }

  static bool _never() => false;

  /// The open book's index of word meanings, and the book and language it is
  /// for. Built after translating, so hovering never calls the model.
  Map<String, String> _words = {};
  String _wordsFor = '';
  final Set<String> _wordQueue = {};
  bool _indexing = false;

  /// Small enough that a page translation asked for meanwhile waits briefly.
  static const _wordBatch = 20;

  /// What [word] of the original text means: the glossary's translation, else
  /// the index's. Null when neither has it.
  String? lookupWord(String word) {
    for (final entry in _glossary.entries) {
      final match = entry.toRegExp()?.firstMatch(word);
      if (match != null && match.group(0) == word) return entry.target;
    }
    final language = _llmConfig.targetLanguageName;
    if (_wordsFor != '${_currentBook?.id}.$language') return null;
    return _words[word.toLowerCase()];
  }

  /// Adds the words of [texts] to the index, in the background. Waits while a
  /// translation is running; what is left is taken up on the next call.
  Future<void> indexWords(Iterable<String> texts) async {
    final book = _currentBook;
    if (book == null || !aiConfigured) return;
    final language = _llmConfig.targetLanguageName;
    final key = '${book.id}.$language';
    if (_wordsFor != key) {
      _wordsFor = key;
      _wordQueue.clear();
      _words = {};
      final saved = await repo.loadWords(book.id, language);
      if (_wordsFor != key) return;
      _words = {...saved, ..._words};
    }
    _wordQueue.addAll(
      indexableWords(texts).where((word) => !_words.containsKey(word)),
    );
    if (_indexing) return;
    _indexing = true;
    try {
      while (_wordQueue.isNotEmpty &&
          !_translating &&
          _loadingParagraphs.isEmpty &&
          _wordsFor == key &&
          _currentBook?.id == book.id &&
          _llmConfig.targetLanguageName == language) {
        final batch = _wordQueue.take(_wordBatch).toList();
        final found = await llm.translateWords(
          config: _requestConfig,
          words: batch,
        );
        if (_wordsFor != key) break;
        _wordQueue.removeAll(batch);
        if (found.isEmpty) continue;
        _words.addAll(found);
        await repo.saveWords(book.id, language, _words);
      }
    } catch (_) {
      // The index is an extra: try again after the next translation.
    } finally {
      _indexing = false;
    }
  }

  /// Publishes the in-flight sentence text for the typewriter preview.
  /// Rebuilds are throttled so a fast stream does not flood the widget tree;
  /// the final text is always published by the surrounding notifyListeners.
  void _updateStreaming(String paragraphId, String accumulated) {
    _streamingTranslations[paragraphId] = accumulated;
    final now = DateTime.now();
    final last = _lastStreamNotify;
    if (last == null || now.difference(last) >= kStreamNotifyInterval) {
      _lastStreamNotify = now;
      notifyListeners();
    }
  }

  void _clearStreaming(String paragraphId) {
    _streamingTranslations.remove(paragraphId);
    if (_streamingTranslations.isEmpty) {
      _lastStreamNotify = null;
    }
  }

  /// Translates [text] sentence-by-sentence into `_partials[id]` so the reader
  /// can render completed sentences while later ones are still in flight.
  ///
  /// Returns false when it ended early: [stopped] turned true, or the chapter
  /// or the settings changed. Throws when a sentence fails; the sentences
  /// before it are kept, so a retry continues from there.
  ///
  /// After the pass, the result is validated; if the paragraph is flagged and
  /// its one automatic retry is still available, it is translated again with a
  /// quality hint describing the problems found. Manual retries in
  /// [retranslateParagraph] stay unlimited — this only adds a single automatic
  /// second chance.
  Future<bool> _translateSentences(
    String id,
    String text,
    List<String> chapterParagraphs, {
    bool Function() stopped = _never,
    void Function(int attempt)? onRetry,
  }) async {
    final chapterMap = _chapterTranslations;
    final sources = splitSentences(text);
    if (sources.isEmpty) return false;
    var partial = _partials.putIfAbsent(
      id,
      () => _PartialTranslation(sources, _glossary),
    );

    Future<bool> runPass(String? retryHint) async {
      final done = partial.replies;
      while (done.length < sources.length) {
        if (stopped()) return false;
        final at = done.length;
        final result = await _translateSentence(
          id,
          partial.masked[at].text,
          _buildMemoryContext(
            chapterParagraphs,
            _parseParagraphIndex(id) ?? 0,
            before: _sentencesBefore(partial),
            retryHint: retryHint,
          ),
          stopped: stopped,
          onRetry: onRetry,
        );
        if (result == null || !identical(chapterMap, _chapterTranslations)) {
          return false;
        }
        if (!identical(partial, _partials[id])) return false;
        // A stopped run and the one that replaced it can both be waiting for
        // the same sentence; the first reply counts.
        if (done.length == at) {
          done.add(result);
          notifyListeners();
        }
      }
      return true;
    }

    if (!await runPass(null)) {
      // Keep the partial in place: a run that replaced this one (e.g. after
      // cancel) owns the same _PartialTranslation and must continue from it.
      return false;
    }

    final issues = _applyValidation(id, partial);
    if (issues.isEmpty) {
      _autoRetries.remove(id);
    } else if ((_autoRetries[id] ?? 0) == 0 &&
        !stopped() &&
        identical(chapterMap, _chapterTranslations)) {
      // One automatic retry with a quality hint. The flagged result already
      // stored stays visible while the retry runs; only a successful second
      // pass replaces it.
      _autoRetries[id] = (_autoRetries[id] ?? 0) + 1;
      _partials.remove(id);
      partial = _PartialTranslation(sources, _glossary);
      _partials[id] = partial;
      final hint =
          'The previous translation of this paragraph was flagged '
          '(${issues.map((i) => i.label).join(', ')}). '
          'Produce a complete, correct translation in the target language — '
          'do not copy or repeat the source text.';
      if (!await runPass(hint)) {
        if (identical(partial, _partials[id])) _partials.remove(id);
        return false;
      }
      if (_applyValidation(id, partial).isEmpty) {
        _autoRetries.remove(id);
      }
    }
    _partials.remove(id);
    notifyListeners();
    return true;
  }

  /// One sentence, with up to two retries. Null when [stopped] turned true
  /// before an answer came.
  Future<TranslationResult?> _translateSentence(
    String id,
    String sentence,
    String? memoryContext, {
    required bool Function() stopped,
    void Function(int attempt)? onRetry,
  }) async {
    // "* * *" and the like: nothing to translate.
    if (!RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(sentence)) {
      return TranslationResult(paragraphId: id, translation: sentence);
    }
    var context = memoryContext;
    var consecutiveFailures = 0;
    try {
      for (var attempt = 1; ; attempt++) {
        try {
          final result = await llm.translateOneStreaming(
            config: _requestConfig,
            id: id,
            sentence: sentence,
            includeNotes: _showNotes,
            context: context,
            stopped: stopped,
            onDelta: (text) => _updateStreaming(id, text),
          );
          if (result.translation.trim().isEmpty) {
            throw const LlmException(
              'The AI did not return a translation. Tap the paragraph to retry.',
            );
          }
          consecutiveFailures = 0; // reset on success
          return result;
        } catch (e) {
          if (stopped()) return null;
          if (_isContextOverflow(e)) {
            // A sentence is short, so the context is what does not fit.
            if (context == null) rethrow;
            context = null;
            continue;
          }
          consecutiveFailures++;
          // Circuit breaker: after 2 consecutive non-context failures,
          // stop retrying — the API is likely down or the model is broken.
          if (consecutiveFailures >= 2 && attempt > 1) rethrow;
          if (attempt >= 3) rethrow;
          onRetry?.call(attempt);
          final delay = (1 << (attempt - 1)).clamp(1, 4);
          await Future<void>.delayed(Duration(seconds: delay));
          if (stopped()) return null;
        }
      }
    } finally {
      _clearStreaming(id);
    }
  }

  /// The last few translated sentences of the paragraph being translated, so
  /// pronouns, names and tone carry over to the next one.
  TranslatedPair? _sentencesBefore(_PartialTranslation partial) {
    final pairs = partial.pairs;
    if (pairs.isEmpty) return null;
    final last = pairs.sublist(pairs.length > 2 ? pairs.length - 2 : 0);
    return (
      source: last.map((p) => p.source).join(' '),
      translation: _joinSentences(last.map((p) => p.translation)),
    );
  }

  String _joinSentences(Iterable<String> sentences) {
    // Chinese and Japanese put no space between sentences.
    final spaceless = RegExp(
      'chinese|japanese|中文|日本',
      caseSensitive: false,
    ).hasMatch(_llmConfig.targetLanguageName);
    return sentences.join(spaceless ? '' : ' ');
  }

  TranslationResult _assemble(String id, _PartialTranslation partial) {
    final pairs = partial.pairs;
    final notes = [
      for (final r in partial.replies)
        if (r.note?.trim() case final note? when note.isNotEmpty) note,
    ];
    return TranslationResult(
      paragraphId: id,
      translation: _joinSentences(pairs.map((p) => p.translation)),
      note: notes.isEmpty ? null : notes.join('\n'),
      sentences: pairs,
    );
  }

  /// Validate the model's replies against the masked source, then store the
  /// paragraph with its glossary terms restored. Flags the paragraph when the
  /// validator finds issues; a clean result clears any previous flag.
  ///
  /// Returns the issues found (empty when the result is clean).
  List<Issue> _applyValidation(
    String paragraphId,
    _PartialTranslation partial,
  ) {
    final issues = validate(
      source: partial.masked.map((m) => m.text).join(' '),
      output: _joinSentences(partial.replies.map((r) => r.translation.trim())),
      targetLang: _targetIsoCode(),
      semanticCheck: true,
    );
    if (issues.isEmpty) {
      _flaggedParagraphs.remove(paragraphId);
      _paragraphIssues.remove(paragraphId);
      _qualityScores.remove(paragraphId);
    } else {
      _flaggedParagraphs.add(paragraphId);
      _paragraphIssues[paragraphId] = issues;
      _qualityScores[paragraphId] = qualityScore(issues);
    }
    _chapterTranslations[paragraphId] = _assemble(paragraphId, partial);
    _runTermConsistency();
    _persistFlags();
    return issues;
  }

  /// Cross-checks the translations loaded for the open chapter: a proper-noun
  /// -like term rendered one way in most paragraphs and another way in a few
  /// is flagged on the minority paragraphs. The flag is additive and never
  /// part of the returned issues from [_applyValidation] — it describes the
  /// chapter as a whole, so retranslating a single paragraph cannot fix it.
  void _runTermConsistency() {
    final book = _parsedBook;
    if (book == null || _currentChapterIndex >= book.chapters.length) return;
    final paragraphs = book.chapters[_currentChapterIndex].paragraphs;
    final pairs = <({int index, String source, String output})>[];
    for (var i = 0; i < paragraphs.length; i++) {
      final t = _chapterTranslations['p-$i'];
      if (t == null || t.translation.trim().isEmpty) continue;
      pairs.add((index: i, source: paragraphs[i], output: t.translation));
    }
    final flagged = inconsistentTermParagraphs(pairs: pairs);
    if (flagged.isEmpty) return;
    for (final i in flagged) {
      final id = 'p-$i';
      _flaggedParagraphs.add(id);
      final existing = _paragraphIssues[id];
      if (existing == null) {
        _paragraphIssues[id] = [Issue.termInconsistency];
      } else if (!existing.contains(Issue.termInconsistency)) {
        _paragraphIssues[id] = [...existing, Issue.termInconsistency];
      }
    }
    unawaited(_persistFlags());
    notifyListeners();
  }

  Future<void> _persistFlags() async {
    final b = _currentBook;
    final chapterId = _currentChapterId;
    if (b == null || chapterId == null || !_saveTranslations) return;
    await repo.saveFlags(b.id, chapterId, _flaggedParagraphs.toList());
  }

  /// Proper-noun-like terms from the open chapter that could become glossary
  /// entries: terms the model translated away at least once, minus anything
  /// already pinned in the glossary. Used by the glossary sheet's
  /// auto-suggest panel; empty when no book is open or nothing is translated.
  List<glossary_suggest.GlossarySuggestion> glossarySuggestions() {
    final book = _parsedBook;
    if (book == null || _currentChapterIndex >= book.chapters.length) {
      return const [];
    }
    final paragraphs = book.chapters[_currentChapterIndex].paragraphs;
    final pairs = <({int index, String source, String output})>[];
    for (var i = 0; i < paragraphs.length; i++) {
      final t = _chapterTranslations['p-$i'];
      if (t == null || t.translation.trim().isEmpty) continue;
      pairs.add((index: i, source: paragraphs[i], output: t.translation));
    }
    return glossary_suggest.glossarySuggestions(
      pairs: pairs,
      existingSources: _glossary.entries.map((e) => e.source),
    );
  }

  /// True when the provider rejected the request because the prompt exceeds
  /// the model's context window (e.g. "Prompt is too long: 14820 tokens >
  /// 8192 maximum context"). Retrying unchanged cannot help; the
  /// sentence is sent again without its context.
  static bool _isContextOverflow(Object? e) =>
      e is LlmException &&
      RegExp(
        r'too long|maximum context|context length|context window',
        caseSensitive: false,
      ).hasMatch(e.message);

  static int? _parseParagraphIndex(String paragraphId) {
    if (!paragraphId.startsWith('p-')) return null;
    return int.tryParse(paragraphId.substring(2));
  }

  /// ISO 639-1 code for the configured target language; the validator's
  /// script and untranslated checks key off these codes, not display names
  /// like 'Vietnamese'. Falls back to the first token of the language name.
  String _targetIsoCode() {
    final name = _llmConfig.targetLanguageName.toLowerCase().trim();
    switch (name) {
      case 'japanese':
        return 'ja';
      case 'chinese':
      case 'mandarin':
        return 'zh';
      case 'vietnamese':
        return 'vi';
      case 'myanmar':
      case 'burmese':
        return 'my';
      case 'thai':
        return 'th';
      case 'korean':
        return 'ko';
      case 'russian':
        return 'ru';
      case 'arabic':
        return 'ar';
      case 'german':
        return 'de';
      case 'french':
        return 'fr';
      case 'spanish':
        return 'es';
      case 'indonesian':
        return 'id';
      case 'italian':
        return 'it';
      case 'portuguese':
        return 'pt';
      default:
        return name.split(RegExp(r'[-_ ]')).first;
    }
  }

  String? _buildMemoryContext(
    List<String> chapterParagraphs,
    int index, {
    TranslatedPair? before,
    String? retryHint,
  }) {
    final previous = previousPairs(
      index: index,
      sameChapter: (_) => true,
      pairAt: (i) => _chapterPairAt(chapterParagraphs, i),
    ).pairs;
    final (memoryInstruction, memoryReference) = memoryBlock(
      notes: _notes,
      previous: [...previous, ?before],
    );
    final hint = (retryHint == null || retryHint.isEmpty) ? null : retryHint;
    if (memoryInstruction.isEmpty && memoryReference.isEmpty && hint == null) {
      return null;
    }
    return [
      if (memoryInstruction.isNotEmpty) memoryInstruction,
      if (memoryReference.isNotEmpty) memoryReference,
      ?hint,
    ].join('\n\n');
  }

  /// Translate the paragraphs on the current page in reading order, sentence
  /// by sentence, showing every sentence as soon as it is translated.
  /// Returns false when it was stopped by [cancelTranslation], by opening
  /// another chapter or book, or when another run is still going.
  Future<bool> translatePage(
    ParsedBook book,
    int chapterIndex,
    List<String> paragraphIds,
    Map<String, String> texts,
  ) async {
    if (_translating) return false;
    final chapter = book.chapters[chapterIndex];
    final chapterId = chapter.id;
    _currentChapterId = chapterId;

    // Only translate what we don't already have.
    final pending = <MapEntry<String, String>>[];
    for (final id in paragraphIds) {
      if (!_chapterTranslations.containsKey(id) &&
          !_loadingParagraphs.contains(id)) {
        final text = texts[id];
        if (text != null && text.trim().isNotEmpty) {
          pending.add(MapEntry(id, text));
        }
      }
    }
    if (pending.isEmpty) return true;

    for (final entry in pending) {
      _loadingParagraphs.add(entry.key);
      _paragraphErrors.remove(entry.key);
    }
    final run = ++_runId;
    bool stopped() => run != _runId;
    _runParagraphs = {for (final e in pending) e.key};
    _translating = true;
    _translationDoneParagraphs = 0;
    _translationTotalParagraphs = pending.length;
    notifyListeners();

    try {
      for (var idx = 0; idx < pending.length; idx++) {
        if (stopped()) break;
        final entry = pending[idx];
        final id = entry.key;

        _currentChunkParagraphs = {id};
        _translationProgress =
            'Translating ${idx + 1}/$_translationTotalParagraphs…';
        notifyListeners();

        try {
          final done = await _translateSentences(
            id,
            entry.value,
            chapter.paragraphs,
            stopped: stopped,
            onRetry: (attempt) {
              if (stopped()) return;
              _translationProgress =
                  'Retry $attempt/2 in ${attempt}s · '
                  'paragraph ${idx + 1}/$_translationTotalParagraphs';
              notifyListeners();
            },
          );
          if (stopped()) {
            // The sentence in flight was the paragraph's last one: keep it.
            if (done) await _cacheChapterFor(book, chapterId);
            return false;
          }
          if (done) _translationDoneParagraphs += 1;
        } catch (e) {
          if (stopped()) return false;
          _paragraphErrors[id] = e.toString();
        }

        _loadingParagraphs.remove(id);
        _currentChunkParagraphs = const <String>{};
        notifyListeners();

        if (_currentBook != null) {
          await _cacheChapterFor(book, chapterId);
        }
      }
      return !stopped();
    } finally {
      // A stopped run was already cleaned up by [_endRun]; the state now
      // belongs to whatever replaced it.
      if (!stopped()) {
        _endRun();
        notifyListeners();
      }
    }
  }

  /// Returns the already-stored source=>translation pair at [index] in the
  /// chapter, or null when that paragraph has no translation yet.
  TranslatedPair? _chapterPairAt(List<String> chapterParagraphs, int index) {
    if (index < 0 || index >= chapterParagraphs.length) return null;
    final id = 'p-$index';
    final source = chapterParagraphs[index];
    final translation = _chapterTranslations[id]?.translation;
    if (source.trim().isEmpty) return null;
    if (translation == null || translation.trim().isEmpty) return null;
    return (source: source, translation: translation);
  }

  Future<void> _cacheChapter() async {
    final book = _parsedBook;
    if (book == null) return;
    await _cacheChapterFor(book, book.chapters[_currentChapterIndex].id);
  }

  /// Max paragraphs kept in the in-memory chapter cache. Older entries are
  /// evicted (LRU) when exceeded, keeping memory bounded for large books.
  static const int kMaxCacheSize = 500;

  Future<void> _cacheChapterFor(ParsedBook book, String chapterId) async {
    final b = _currentBook;
    if (b == null || !_saveTranslations) return;
    // Evict oldest entries when cache grows unbounded.
    if (_chapterTranslations.length > kMaxCacheSize) {
      final loading = _loadingParagraphs;
      final toEvict = _chapterTranslations.keys
          .where((k) => !loading.contains(k))
          .take(_chapterTranslations.length - kMaxCacheSize)
          .toList();
      for (final k in toEvict) {
        _chapterTranslations.remove(k);
        _paragraphIssues.remove(k);
        _flaggedParagraphs.remove(k);
      }
    }
    await repo.saveCachedTranslations(
      b.id,
      chapterId,
      _llmConfig,
      _chapterTranslations,
      variant: _cacheVariant,
    );
  }

  /// Load a book: parse + restore cached translations for current chapter.
  Future<void> loadChapterTranslations(
    ParsedBook book,
    int chapterIndex,
  ) async {
    final b = _currentBook;
    if (b == null) return;
    final chapterId = book.chapters[chapterIndex].id;
    _endRun();
    _loadingParagraphs.clear();
    _currentChapterId = chapterId;
    final chapterMap = _chapterTranslations = {};
    _partials.clear();
    _paragraphErrors.clear();
    final cached = await repo.loadCachedTranslations(
      b.id,
      chapterId,
      _llmConfig,
      variant: _cacheVariant,
    );
    // Another chapter was opened while this one was loading.
    if (!identical(chapterMap, _chapterTranslations)) return;
    if (cached != null) chapterMap.addAll(cached);
    // Cached validator flags are intentionally NOT restored: they were saved
    // under an older validation pass and may be stale (e.g. flagged by a rule
    // that has since been relaxed). Flags regenerate from scratch: term
    // consistency runs below, paragraph validation runs on (re)translation.
    // Persisting the fresh set also corrects the stale flags on disk.
    _flaggedParagraphs = {};
    _paragraphIssues.clear();
    _manualRetries.clear();
    _qualityScores.clear();
    _runTermConsistency();
    unawaited(_persistFlags());
    notifyListeners();
  }

  /// Forgets the translations of [paragraphIds] in the open chapter, on
  /// screen and saved, for the language, model and style in use.
  Future<void> clearTranslations(Iterable<String> paragraphIds) async {
    final ids = paragraphIds.toSet();
    _forget(ids);
    final book = _currentBook;
    final chapterId = _currentChapterId;
    if (book != null && chapterId != null) {
      final variant = _cacheVariant;
      final config = _llmConfig;
      // What is saved, not what is shown: unsaved ones must stay unsaved.
      final saved = await repo.loadCachedTranslations(
        book.id,
        chapterId,
        config,
        variant: variant,
      );
      if (saved != null) {
        await repo.saveCachedTranslations(book.id, chapterId, config, {
          for (final e in saved.entries)
            if (!ids.contains(e.key)) e.key: e.value,
        }, variant: variant);
      }
      final flags = await repo.loadFlags(book.id, chapterId);
      await repo.saveFlags(book.id, chapterId, [
        for (final id in flags)
          if (!ids.contains(id)) id,
      ]);
    }
    notifyListeners();
  }

  /// Forgets every translation of the open book, in all languages, models
  /// and styles.
  Future<void> clearBookTranslations() async {
    final book = _currentBook;
    if (book == null) return;
    _forget({..._chapterTranslations.keys, ..._partials.keys});
    _paragraphErrors.clear();
    await repo.removeBookTranslations(book.id);
    notifyListeners();
  }

  void _forget(Set<String> ids) {
    _endRun();
    for (final id in ids) {
      _chapterTranslations.remove(id);
      _partials.remove(id);
      _paragraphErrors.remove(id);
      _flaggedParagraphs.remove(id);
      _paragraphIssues.remove(id);
    }
    notifyListeners();
  }

  /// Remove the validation flag (and its cached issues) for a paragraph.
  void clearFlag(String paragraphId) {
    _flaggedParagraphs.remove(paragraphId);
    _paragraphIssues.remove(paragraphId);
    _persistFlags();
    notifyListeners();
  }

  /// Drop any cached translation/error for a paragraph and translate again —
  /// used by the "re-translate" action on flagged results.
  Future<void> retranslateParagraph(String paragraphId, String text) async {
    if (_loadingParagraphs.contains(paragraphId)) return;
    _chapterTranslations.remove(paragraphId);
    _partials.remove(paragraphId);
    _paragraphErrors.remove(paragraphId);
    await translateParagraph(paragraphId, text);
  }

  /// Re-translates a paragraph with a quality hint built from the issues it
  /// is currently flagged with, and keeps the new result only when it is
  /// clean or strictly better than the stored translation (fewer issues,
  /// or the same count without repeating any issue). A worse or equally
  /// broken second attempt never replaces what is on screen. Pass
  /// [allowUnflagged] to also retry a paragraph that has no stored issues:
  /// the new result is then adopted only when it validates clean, so a
  /// second attempt can never make a passing paragraph worse. Returns true
  /// when the new translation was adopted; false when it was kept the old
  /// one, or when nothing could run (loading, nothing stored, empty text).
  Future<bool> retryTranslationQuality(
    String paragraphId,
    String text, {
    bool allowUnflagged = false,
  }) async {
    if (_loadingParagraphs.contains(paragraphId)) return false;
    final old = _chapterTranslations[paragraphId];
    if (old == null || text.trim().isEmpty) return false;
    final oldIssues = List<Issue>.of(issuesFor(paragraphId));
    if (oldIssues.isEmpty && !allowUnflagged) return false;
    // Cap manual retries so a persistently-broken paragraph can't loop forever.
    if ((_manualRetries[paragraphId] ?? 0) >= kMaxManualRetries) return false;
    _manualRetries[paragraphId] = (_manualRetries[paragraphId] ?? 0) + 1;
    final chapterMap = _chapterTranslations;
    final book = _parsedBook;
    final chapter = book != null && _currentChapterIndex < book.chapters.length
        ? book.chapters[_currentChapterIndex]
        : null;
    _loadingParagraphs.add(paragraphId);
    notifyListeners();
    try {
      final sources = splitSentences(text);
      if (sources.isEmpty) return false;
      final hint = oldIssues.isEmpty
          ? 'Produce a fresh, complete, correct translation in the target '
                'language — do not copy or repeat the source text.'
          : 'The previous translation of this paragraph was flagged '
                '(${oldIssues.map((i) => i.label).join(', ')}). '
                'Produce a complete, correct translation in the target language '
                '— do not copy or repeat the source text.';
      final partial = _PartialTranslation(sources, _glossary);
      for (final at in List.generate(sources.length, (i) => i)) {
        final result = await _translateSentence(
          paragraphId,
          partial.masked[at].text,
          _buildMemoryContext(
            chapter?.paragraphs ?? const [],
            _parseParagraphIndex(paragraphId) ?? 0,
            before: _sentencesBefore(partial),
            retryHint: hint,
          ),
          stopped: _never,
        );
        if (result == null || !identical(chapterMap, _chapterTranslations)) {
          return false;
        }
        partial.replies.add(result);
      }
      if (!identical(chapterMap, _chapterTranslations)) return false;
      final newIssues = _applyValidation(paragraphId, partial);
      final adopted = oldIssues.isEmpty
          // No stored baseline: only a clean retranslation is adopted, so a
          // retry of a passing paragraph can never leave it worse.
          ? newIssues.isEmpty
          : newIssues.length < oldIssues.length ||
                !newIssues.any(oldIssues.contains);
      if (adopted) {
        _autoRetries.remove(paragraphId);
        _manualRetries.remove(paragraphId);
        await _cacheChapter();
      } else {
        // The worse attempt must not linger: restore what was stored.
        _chapterTranslations[paragraphId] = old;
        if (_flaggedParagraphs.contains(paragraphId) && oldIssues.isNotEmpty) {
          _paragraphIssues[paragraphId] = oldIssues;
        } else {
          _flaggedParagraphs.remove(paragraphId);
          _paragraphIssues.remove(paragraphId);
        }
      }
      return adopted;
    } finally {
      _partials.remove(paragraphId);
      if (identical(chapterMap, _chapterTranslations)) {
        _loadingParagraphs.remove(paragraphId);
        notifyListeners();
      }
    }
  }

  /// Ask the model to draft per-book reading notes from excerpts of the
  /// current book, then save them. Returns the saved draft, or null when
  /// nothing was drafted (no book open / already drafting).
  Future<String?> draftBookNotes() async {
    if (_draftingNotes) return null;
    final book = _parsedBook;
    if (book == null) return null;
    _draftingNotes = true;
    notifyListeners();
    try {
      final chapterTexts = [for (final c in book.chapters) c.paragraphs];
      var excerpts = notesExcerpts(chapterTexts);
      // Small local models often have only ~8k tokens of context; cap the
      // combined excerpt text so the drafting prompt can't overflow it.
      if (excerpts.fold<int>(0, (n, s) => n + s.length) > 3000) {
        excerpts = [
          excerpts.join('\n\n').substring(0, 3000).replaceAll('\n\n', '\n'),
        ];
      }
      final prompt = notesDraftPrompt(
        title: book.title,
        targetLang: _llmConfig.targetLanguageName,
        excerpts: excerpts,
        knowledge: _bookKind == BookKind.nonFiction,
      );
      final reply = await llm.draftBookNotes(
        config: _llmConfig,
        userPrompt: prompt,
      );
      final cleaned = cleanNotesDraft(reply);
      await saveNotes(cleaned);
      return cleaned;
    } finally {
      _draftingNotes = false;
      notifyListeners();
    }
  }
}
