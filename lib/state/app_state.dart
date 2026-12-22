import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:flutter/foundation.dart';

import '../models/models.dart';
import '../services/book_parser.dart';
import '../services/llm_client.dart';
import '../services/settings_repository.dart';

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

  // ------------------------------------------------------------ translations

  /// Translations for the currently open chapter, keyed by paragraph id.
  Map<String, TranslationResult> _chapterTranslations = {};
  Map<String, TranslationResult> get chapterTranslations =>
      Map.unmodifiable(_chapterTranslations);

  final Set<String> _loadingParagraphs = {};
  Set<String> get loadingParagraphs => Set.unmodifiable(_loadingParagraphs);

  final Map<String, String> _paragraphErrors = {};
  String? errorFor(String paragraphId) => _paragraphErrors[paragraphId];

  /// Translate one paragraph. Returns the result or throws [LlmException].
  Future<TranslationResult> translateParagraph(
    String paragraphId,
    String text,
  ) async {
    _loadingParagraphs.add(paragraphId);
    _paragraphErrors.remove(paragraphId);
    notifyListeners();
    try {
      final results = await llm.translateBatch(
        config: _llmConfig,
        paragraphs: {paragraphId: text},
        includeNotes: _showNotes,
      );
      final result = results[paragraphId];
      if (result == null) {
        throw const LlmException(
          'The AI did not return a translation for this paragraph.',
        );
      }
      _chapterTranslations[paragraphId] = result;
      await _cacheChapter();
      notifyListeners();
      return result;
    } catch (e) {
      _paragraphErrors[paragraphId] = e.toString();
      notifyListeners();
      rethrow;
    } finally {
      _loadingParagraphs.remove(paragraphId);
      notifyListeners();
    }
  }

  /// Translate many paragraphs at once (batch mode / auto-translate).
  Future<void> translateChapter(
    ParsedBook book,
    int chapterIndex,
    List<String> paragraphIds,
    Map<String, String> texts,
  ) async {
    final chapterId = book.chapters[chapterIndex].id;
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

    for (final id in pending.keys) {
      _loadingParagraphs.add(id);
    }
    notifyListeners();

    try {
      // Chunk into batches of 8 paragraphs to keep prompts small.
      const chunkSize = 8;
      final entries = pending.entries.toList();
      for (var i = 0; i < entries.length; i += chunkSize) {
        final chunk = Map.fromEntries(entries.skip(i).take(chunkSize));
        final results = await llm.translateBatch(
          config: _llmConfig,
          paragraphs: chunk,
          includeNotes: _showNotes,
        );
        _chapterTranslations.addAll(results);
        for (final id in chunk.keys) {
          _loadingParagraphs.remove(id);
        }
        notifyListeners();
      }
      await _cacheChapterFor(book, chapterId);
    } catch (e) {
      for (final id in pending.keys) {
        _loadingParagraphs.remove(id);
        _paragraphErrors[id] = e.toString();
      }
      notifyListeners();
      rethrow;
    } finally {
      for (final id in pending.keys) {
        _loadingParagraphs.remove(id);
      }
      notifyListeners();
    }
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
    );
  }

  /// Load a book: parse + restore cached translations for current chapter.
  Future<void> loadChapterTranslations(
    ParsedBook book,
    int chapterIndex,
  ) async {
    final b = _currentBook;
    if (b == null) return;
    _chapterTranslations = {};
    _paragraphErrors.clear();
    final cached = await repo.loadCachedTranslations(
      b.id,
      book.chapters[chapterIndex].id,
      _llmConfig,
    );
    if (cached != null) _chapterTranslations.addAll(cached);
    notifyListeners();
  }

  void clearChapterTranslations() {
    _chapterTranslations = {};
    _paragraphErrors.clear();
    notifyListeners();
  }
}
