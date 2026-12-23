import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:flutter/foundation.dart';

import '../models/models.dart';
import '../services/book_memory.dart';
import '../services/book_parser.dart';
import '../services/glossary.dart';
import '../services/llm_client.dart';
import '../services/settings_repository.dart';
import '../services/translation_validators.dart';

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
  static const Set<String> _supportedExtensions = {
    '.epub',
    '.txt',
    '.md',
  };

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
    } catch (e) {
      _parseError = e is BookParseException ? e.message : e.toString();
      _parsedBook = null;
    }
    _parsing = false;
    notifyListeners();
  }

  void closeBook() {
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
    _llmConfig = config;
    await repo.saveLlmConfig(config);
    notifyListeners();
  }

  // -------------------------------------------------------------- reader ---

  bool _autoTranslate = false;
  bool get autoTranslate => _autoTranslate;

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

  Future<void> loadReaderPrefs() async {
    _autoTranslate = await repo.loadAutoTranslate();
    _showNotes = await repo.loadShowNotes();
    _fontSize = await repo.loadFontSize();
    _lineHeight = await repo.loadLineHeight();
    _fontFamily = await repo.loadFontFamily();
    _readTheme = await repo.loadReadTheme();
    _margins = await repo.loadMargins();
    _pageView = await repo.loadPageView();
    _bilingualMode = await repo.loadBilingualMode();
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

  /// 'off' shows only the translation; 'interleaved' alternates original and
  /// translated paragraphs; 'sideBySide' shows the original and the
  /// translation in two page columns.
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

  final Set<String> _loadingParagraphs = {};
  Set<String> get loadingParagraphs => Set.unmodifiable(_loadingParagraphs);

  final Map<String, String> _paragraphErrors = {};
  String? errorFor(String paragraphId) => _paragraphErrors[paragraphId];

  /// True while [translateChapter] is processing chunks.
  bool _translating = false;
  bool get translating => _translating;

  /// Human-readable progress line, e.g. "Translating chunk 2/5…".
  String? _translationProgress;
  String? get translationProgress => _translationProgress;

  /// Paragraph-level progress for the running chapter translation.
  int _translationDoneParagraphs = 0;
  int _translationTotalParagraphs = 0;

  /// Chunk-level progress: which chunk of the chapter is in flight.
  int _translationChunkIndex = 0;
  int _translationChunkTotal = 0;
  int _translationChunkSize = 0;
  int get translationChunkIndex => _translationChunkIndex;
  int get translationChunkTotal => _translationChunkTotal;
  int get translationChunkSize => _translationChunkSize;
  bool get hasChunkProgress => _translationChunkTotal > 0;

  /// Paragraph ids of the chunk currently being translated (shown with a
  /// spinner); queued paragraphs from later chunks show a calm "queued"
  /// marker instead so the chunk split is visible in the reading flow.
  Set<String> _currentChunkParagraphs = const <String>{};
  Set<String> get currentChunkParagraphs => _currentChunkParagraphs;

  /// Effective chunking limits for the running translation. These start at
  /// the user's configured values but shrink automatically when the provider
  /// rejects prompts as too long (small-context local models), then reset at
  /// the start of each chapter translation.
  int _effectiveChunkBudget = 4000;
  int _effectiveChunkMaxParagraphs = 4;
  bool _effectiveContext = true;

  /// Below this effective budget the memory/context tail is dropped from
  /// prompts too, since that overhead alone can exceed a tiny model's window.
  static const int _shrinkContextFloor = 1500;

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

  /// When true, bilingual view hides paragraphs without a flag.
  bool _flaggedOnly = false;
  bool get flaggedOnly => _flaggedOnly;
  void setFlaggedOnly(bool v) {
    _flaggedOnly = v;
    notifyListeners();
  }

  /// Signature of the glossary mixed into cache keys: editing a glossary
  /// entry invalidates previously cached translations automatically.
  String get _glossarySig =>
      _glossary.isEmpty ? '' : _glossary.toJson().toString().hashCode.toString();

  /// Per-book AI-drafted reading notes.
  String _notes = '';
  String get notes => _notes;
  bool get hasNotes => _notes.trim().isNotEmpty;

  bool _draftingNotes = false;
  bool get draftingNotes => _draftingNotes;

  /// Bilingual mode: 'off' | 'interleaved' | 'sideBySide'.
  String _bilingualMode = 'off';
  String get bilingualMode => _bilingualMode;
  bool get bilingualOff => _bilingualMode == 'off';

  /// Replace the glossary of the current book. Cached translations are
  /// invalidated implicitly through [_glossarySig].
  Future<void> saveGlossary(Glossary g) async {
    _glossary = g;
    final book = _currentBook;
    if (book != null) await repo.saveGlossary(book.id, g);
    notifyListeners();
  }

  /// Persist (or clear) the book's reading notes.
  Future<void> saveNotes(String v) async {
    _notes = v;
    final book = _currentBook;
    if (book != null) await repo.saveNotes(book.id, v);
    notifyListeners();
  }

  /// Toggles the non-fiction system-prompt mode, persisted with the config.
  Future<void> saveNonFiction(bool value) async {
    _llmConfig = _llmConfig.copyWith(nonFiction: value);
    await repo.saveLlmConfig(_llmConfig);
    notifyListeners();
  }

  int get translationDoneParagraphs => _translationDoneParagraphs;
  int get translationTotalParagraphs => _translationTotalParagraphs;

  bool _translationCancelled = false;

  /// Ask a running chapter translation to stop after the current chunk.
  void cancelTranslation() {
    _translationCancelled = true;
  }

  /// Translate one paragraph. Returns the result or throws [LlmException].
  Future<TranslationResult> translateParagraph(
    String paragraphId,
    String text,
  ) async {
    _loadingParagraphs.add(paragraphId);
    _paragraphErrors.remove(paragraphId);
    notifyListeners();
    try {
      final masked = _glossary.mask(text);
      final results = await llm.translateBatch(
        config: _llmConfig,
        paragraphs: {paragraphId: masked.text},
        includeNotes: _showNotes,
      );
      final result = results[paragraphId];
      if (result == null) {
        throw const LlmException(
          'The AI did not return a translation for this paragraph.',
        );
      }
      // _applyValidation stores the unmasked, validated result itself.
      _applyValidation(paragraphId, masked, result);
      await _cacheChapter();
      notifyListeners();
      return result;
    } catch (e) {
      _paragraphErrors[paragraphId] = _isContextOverflow(e)
          ? 'This paragraph is longer than the AI model\'s context window, '
              'so it cannot be translated as one piece. Try a model with a '
              'larger context, or split the paragraph into shorter sentences '
              'in the book file.'
          : e.toString();
      notifyListeners();
      rethrow;
    } finally {
      _loadingParagraphs.remove(paragraphId);
      notifyListeners();
    }
  }

  /// Validate a raw model output against the masked source, then restore
  /// glossary terms. Flags the paragraph when the validator finds issues;
  /// a clean result clears any previous flag.
  void _applyValidation(
    String paragraphId,
    MaskedText masked,
    TranslationResult raw,
  ) {
    final issues = validate(
      source: masked.text,
      output: raw.translation,
      targetLang: _llmConfig.targetLanguageName,
    );
    if (issues.isEmpty) {
      _flaggedParagraphs.remove(paragraphId);
      _paragraphIssues.remove(paragraphId);
    } else {
      _flaggedParagraphs.add(paragraphId);
      _paragraphIssues[paragraphId] = issues;
    }
    _chapterTranslations[paragraphId] = TranslationResult(
      paragraphId: raw.paragraphId,
      translation: Glossary.unmask(raw.translation, masked.terms),
      note: raw.note,
    );
    _persistFlags();
  }

  Future<void> _persistFlags() async {
    final b = _currentBook;
    final chapterId = _currentChapterId;
    if (b == null || chapterId == null) return;
    await repo.saveFlags(b.id, chapterId, _flaggedParagraphs.toList());
  }

  /// Soft character budget per prompt: keeps the request (paragraphs +
  /// instruction overhead + expected JSON response) well inside the context
  /// window of typical models, regardless of how many paragraphs a chapter
  /// has. Also caps the number of paragraphs per chunk, since long chats
  /// degrade JSON reliability faster than long prompts do. Both are
  /// user-configurable via Settings (chunkCharBudget / chunkMaxParagraphs);
  /// the minimums here guard against values too small to work sanely.
  int get _translationCharBudget =>
      _llmConfig.chunkCharBudget < 500 ? 500 : _llmConfig.chunkCharBudget;
  int get _maxChunkParagraphs =>
      _llmConfig.chunkMaxParagraphs < 1 ? 1 : _llmConfig.chunkMaxParagraphs;

  /// How much of the previous chunk's translation to feed back as context
  /// for terminology consistency.
  static const int _contextTailChars = 600;

  /// Write the translation cache to disk every N paragraphs mid-chapter.
  /// Disk I/O otherwise delays the next chunk from appearing on screen;
  /// the final state is always cached when the chapter translation ends.
  static const int _cacheEveryParagraphs = 20;

  /// Group [entries] into chunks that respect both a character budget and a
  /// paragraph-count cap. A single paragraph over the budget gets its own
  /// chunk (splitting mid-paragraph would corrupt the translation).
  List<Map<String, String>> _buildChunks(
    List<MapEntry<String, String>> entries,
  ) {
    final chunks = <Map<String, String>>[];
    var current = <String, String>{};
    var currentChars = 0;
    for (final entry in entries) {
      final isOversized = entry.value.length > _effectiveChunkBudget;
      final wouldOverflow =
          currentChars + entry.value.length > _effectiveChunkBudget;
      final tooMany = current.length >= _effectiveChunkMaxParagraphs;
      if (current.isNotEmpty && (isOversized || wouldOverflow || tooMany)) {
        chunks.add(current);
        current = <String, String>{};
        currentChars = 0;
      }
      current[entry.key] = entry.value;
      currentChars += entry.value.length;
    }
    if (current.isNotEmpty) chunks.add(current);
    return chunks;
  }

  /// True when the provider rejected the request because the prompt exceeds
  /// the model's context window (e.g. "Prompt is too long: 14820 tokens >
  /// 8192 maximum context"). Retrying unchanged cannot help; the fix is to
  /// send fewer characters, so the chunker halves its budget and retries.
  static bool _isContextOverflow(Object? e) =>
      e is LlmException &&
      RegExp(
        r'too long|maximum context|context length|context window',
        caseSensitive: false,
      ).hasMatch(e.message);

  /// Translate many paragraphs at once (batch mode / auto-translate).
  ///
  /// Paragraphs are grouped into character-budgeted chunks; each chunk is
  /// retried once, cached incrementally, and isolated on failure so one bad
  /// chunk never aborts the rest of the chapter. Call [cancelTranslation]
  /// to stop after the current chunk.
  Future<void> translateChapter(
    ParsedBook book,
    int chapterIndex,
    List<String> paragraphIds,
    Map<String, String> texts,
  ) async {
    final chapterId = book.chapters[chapterIndex].id;
    _currentChapterId = chapterId;
    // Only translate what we don't already have.
    final pending = <String, String>{};
    for (final id in paragraphIds) {
      if (!_chapterTranslations.containsKey(id) &&
          !_loadingParagraphs.contains(id)) {
        final text = texts[id];
        if (text != null && text.trim().isNotEmpty) pending[id] = text;
      }
    }
    if (pending.isEmpty) return;

    // Start each chapter run at the user's configured limits; the overflow
    // handler below may shrink them mid-run.
    _effectiveChunkBudget = _translationCharBudget;
    _effectiveChunkMaxParagraphs = _maxChunkParagraphs;
    _effectiveContext = true;

    for (final id in pending.keys) {
      _loadingParagraphs.add(id);
    }
    _translationCancelled = false;
    _translating = true;
    _translationDoneParagraphs = 0;
    _translationTotalParagraphs = pending.length;
    notifyListeners();

    // Book memory: notes + previously translated paragraphs of this chapter
    // give the model context for consistent terminology across the whole run.
    // Dropped automatically if the effective budget shrinks too far, since
    // ~4.5k chars of memory alone can overflow a small-context model.
    var firstPending = paragraphIds.length;
    for (var i = 0; i < paragraphIds.length; i++) {
      if (pending.containsKey(paragraphIds[i])) {
        firstPending = i;
        break;
      }
    }
    final previous = previousPairs(
      index: firstPending,
      sameChapter: (_) => true,
      pairAt: (i) => _translatedPairAt(paragraphIds, texts, i),
    ).pairs;
    final (memoryInstruction, memoryReference) =
        memoryBlock(notes: _notes, previous: previous);
    String? memoryContext;
    if (_effectiveContext &&
        (memoryInstruction.isNotEmpty || memoryReference.isNotEmpty)) {
      final parts = <String>[
        if (memoryInstruction.isNotEmpty) memoryInstruction,
        if (memoryReference.isNotEmpty) memoryReference,
      ];
      memoryContext = parts.join('\n\n');
    }

    final chunks = _buildChunks(pending.entries.toList());
    String? contextTail;
    try {
      _translationChunkTotal = chunks.length;
      for (var i = 0; i < chunks.length; i++) {
        if (_translationCancelled) break;

        final chunk = chunks[i];
        _translationChunkIndex = i + 1;
        _translationChunkSize = chunk.length;
        _currentChunkParagraphs = chunk.keys.toSet();
        _translationProgress =
            'Chunk $_translationChunkIndex/$_translationChunkTotal · '
            '$_translationDoneParagraphs/$_translationTotalParagraphs paragraphs done';
        notifyListeners();

        // Send glossary-masked sources so the model keeps placeholders and
        // names verbatim; restore them after validation.
        final maskedChunk = <String, String>{};
        final maskedById = <String, MaskedText>{};
        for (final entry in chunk.entries) {
          final masked = _glossary.mask(entry.value);
          maskedChunk[entry.key] = masked.text;
          maskedById[entry.key] = masked;
        }

        // Call the model, retrying with a short backoff on transient
        // failures. Local providers (Ollama/oMLX) often need a moment
        // after a 5xx or a busy scheduler, so an immediate retry tends to
        // fail the same way. Context-overflow errors (HTTP 400 "prompt is
        // too long") are different: no amount of waiting helps, the only
        // fix is to send less text, so we stop retrying this chunk and let
        // the split logic below re-chunk it smaller.
        Map<String, TranslationResult>? results;
        Object? lastError;
        var overflow = false;
        for (var attempt = 0; attempt < 3; attempt++) {
          if (_translationCancelled) break;
          try {
            results = await llm.translateBatch(
              config: _llmConfig,
              paragraphs: maskedChunk,
              includeNotes: _showNotes,
              context: [
                if (_effectiveContext) memoryContext,
                if (_effectiveContext) contextTail,
              ]
                  .where((c) => c != null && c.isNotEmpty)
                  .join('\n\n'),
            );
            lastError = null;
            overflow = false;
            break;
          } catch (e) {
            lastError = e;
            if (_isContextOverflow(e)) {
              overflow = true;
              break; // Retrying the same size cannot succeed.
            }
            if (attempt < 2) {
              _translationProgress =
                  'Retry ${attempt + 1}/2 in ${attempt + 1}s · '
                  'chunk ${i + 1}/${chunks.length}';
              notifyListeners();
              await Future.delayed(Duration(seconds: attempt + 1));
            }
          }
        }

        if (overflow) {
          if (chunk.length > 1) {
            // The model rejected this chunk size. Halve the budget and
            // re-split: the sub-chunks go back at the front of the queue
            // so this chapter still translates, just in smaller pieces.
            _effectiveChunkBudget = (_effectiveChunkBudget / 2)
                .floor()
                .clamp(300, _translationCharBudget);
            if (_effectiveChunkBudget == _translationCharBudget) {
              // Already at the floor and still too long: keep the
              // per-chunk paragraph cap as the only remaining lever.
              _effectiveChunkMaxParagraphs =
                  (_effectiveChunkMaxParagraphs / 2).floor().clamp(1, 99);
            }
            _effectiveContext = _effectiveChunkBudget >= _shrinkContextFloor;
            final smaller = _buildChunks(chunk.entries.toList());
            chunks.removeAt(i);
            chunks.insertAll(i, smaller);
            _translationChunkTotal += smaller.length - 1;
            notifyListeners();
            continue;
          }
          // A single paragraph larger than the model's whole context
          // window: nothing we can split, so explain how to work around.
          for (final id in chunk.keys) {
            _paragraphErrors[id] =
                'This paragraph is longer than the AI model\'s context '
                'window, so it cannot be translated as one piece. Try a '
                'model with a larger context, or split the paragraph into '
                'shorter sentences in the book file.';
          }
          continue;
        }

        if (results != null) {
          for (final entry in results.entries) {
            final masked = maskedById[entry.key];
            if (masked != null) {
              // _applyValidation validates and stores the UNMASKED result.
              _applyValidation(entry.key, masked, entry.value);
            } else {
              _chapterTranslations[entry.key] = entry.value;
            }
          }
          _translationDoneParagraphs += chunk.length;
          _translationChunkSize = 0;
          contextTail = _contextTailFrom(results);
          // The model may omit paragraphs even when the call succeeded.
          // Surface those explicitly instead of leaving them silently
          // untranslated with no way to see why.
          for (final id in chunk.keys) {
            if (!_chapterTranslations.containsKey(id)) {
              _paragraphErrors[id] =
                  'The AI did not return a translation for this paragraph. '
                  'Tap the paragraph to retry.';
            }
          }
        } else {
          // Isolate the failure to this chunk's paragraphs and continue.
          for (final id in chunk.keys) {
            _paragraphErrors[id] = lastError is LlmException
                ? lastError.message
                : lastError.toString();
          }
        }

        for (final id in chunk.keys) {
          _loadingParagraphs.remove(id);
        }
        // Paint the finished paragraphs before touching the disk cache, so
        // translations show up immediately instead of waiting on the I/O.
        notifyListeners();

        // Cache periodically so progress survives an app close, but never
        // let the cache write delay the next chunk's paint.
        final paragraphsDone =
            _chapterTranslations.keys.toSet().intersection(pending.keys.toSet()).length;
        if (paragraphsDone % _cacheEveryParagraphs == 0) {
          await _cacheChapterFor(book, chapterId);
        }
      }
    } finally {
      for (final id in pending.keys) {
        _loadingParagraphs.remove(id);
        // Only drop errors for paragraphs skipped due to cancellation;
        // real failures must stay visible so the user can retry.
        if (_translationCancelled && !_chapterTranslations.containsKey(id)) {
          _paragraphErrors.remove(id);
        }
      }
      // Persist everything translated in this run, even if the periodic
      // cache interval above never happened to land exactly.
      if (_currentBook != null) {
        await _cacheChapterFor(book, chapterId);
      }
      _translationProgress = null;
      _translationDoneParagraphs = 0;
      _translationTotalParagraphs = 0;
      _translationChunkIndex = 0;
      _translationChunkTotal = 0;
      _translationChunkSize = 0;
      _currentChunkParagraphs = const <String>{};
      _translating = false;
      notifyListeners();
    }
  }

  /// Number of paragraphs in the current chapter that failed to translate
  /// and can be retried individually.
  int get failedParagraphCount => _paragraphErrors.length;

  /// Last [contextTailChars] of the chunk's translated text, used as loose
  /// context so the next chunk keeps consistent terminology and tone.
  String? _contextTailFrom(Map<String, TranslationResult> results) {
    final buffer = StringBuffer();
    for (final result in results.values) {
      buffer
        ..writeln(result.translation)
        ..writeln();
    }
    final text = buffer.toString().trim();
    if (text.isEmpty) return null;
    return text.length <= _contextTailChars
        ? text
        : text.substring(text.length - _contextTailChars);
  }

  /// Returns the already-stored source=>translation pair at [index], or null
  /// when that paragraph has no (or an incomplete) translation yet.
  TranslatedPair? _translatedPairAt(
    List<String> paragraphIds,
    Map<String, String> texts,
    int index,
  ) {
    if (index < 0 || index >= paragraphIds.length) return null;
    final id = paragraphIds[index];
    final source = texts[id];
    final translation = _chapterTranslations[id]?.translation;
    if (source == null || source.trim().isEmpty) return null;
    if (translation == null || translation.trim().isEmpty) return null;
    return (source: source, translation: translation);
  }

  Future<void> _cacheChapter() async {
    final book = _parsedBook;
    if (book == null) return;
    await _cacheChapterFor(book, book.chapters[_currentChapterIndex].id);
  }

  Future<void> _cacheChapterFor(ParsedBook book, String chapterId) async {
    final b = _currentBook;
    if (b == null) return;
    await repo.saveCachedTranslations(
      b.id,
      chapterId,
      _llmConfig,
      _chapterTranslations,
      glossarySig: _glossarySig,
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
    _currentChapterId = chapterId;
    _chapterTranslations = {};
    _paragraphErrors.clear();
    final cached = await repo.loadCachedTranslations(
      b.id,
      chapterId,
      _llmConfig,
      glossarySig: _glossarySig,
    );
    if (cached != null) _chapterTranslations.addAll(cached);
    // Restore validation flags so the flagged-only filter survives reloads.
    // Detailed issues stay empty until the chapter is re-validated.
    final flagIds = await repo.loadFlags(b.id, chapterId);
    _flaggedParagraphs = flagIds.toSet();
    _paragraphIssues.clear();
    notifyListeners();
  }

  void clearChapterTranslations() {
    _chapterTranslations = {};
    _paragraphErrors.clear();
    _flaggedParagraphs = <String>{};
    _paragraphIssues.clear();
    _currentChapterId = null;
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
  Future<TranslationResult?> retranslateParagraph(String paragraphId, String text) {
    _chapterTranslations.remove(paragraphId);
    _paragraphErrors.remove(paragraphId);
    return translateParagraph(paragraphId, text);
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
      final chapterTexts = [
        for (final c in book.chapters) c.paragraphs,
      ];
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
        knowledge: _llmConfig.nonFiction,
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
