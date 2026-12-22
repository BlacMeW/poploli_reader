import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/models.dart';
import 'glossary.dart';

/// Persists settings, library and translation cache via SharedPreferences.
class SettingsRepository {
  static const _kBooks = 'poploli.books';
  static const _kLlmBaseUrl = 'poploli.llm.baseUrl';
  static const _kLlmApiKey = 'poploli.llm.apiKey';
  static const _kLlmModel = 'poploli.llm.model';
  static const _kTargetLang = 'poploli.llm.targetLang';
  static const _kChunkCharBudget = 'poploli.llm.chunkCharBudget';
  static const _kChunkMaxParagraphs = 'poploli.llm.chunkMaxParagraphs';
  static const _kNonFiction = 'poploli.llm.nonFiction';
  static const _kAutoTranslate = 'poploli.reader.autoTranslate';
  static const _kShowNotes = 'poploli.reader.showNotes';
  static const _kFontSize = 'poploli.reader.fontSize';
  static const _kLineHeight = 'poploli.reader.lineHeight';
  static const _kFontFamily = 'poploli.reader.fontFamily';
  static const _kReadTheme = 'poploli.reader.theme'; // 'light' | 'dark' | 'sepia'
  static const _kMargins = 'poploli.reader.margins';
  static const _kPageView = 'poploli.reader.pageView'; // 'single' | 'double'

  /// 'off' | 'interleaved' | 'sideBySide' — bilingual reading modes.
  static const _kBilingualMode = 'poploli.reader.bilingualMode';

  /// Per-book prefixes for glossary / notes / validation flags.
  static const _glossaryPrefix = 'poploli.glossary.';
  static const _notesPrefix = 'poploli.notes.';
  static const _flagsPrefix = 'poploli.flags.';

  static const String _cachePrefix = 'poploli.cache.';

  SharedPreferences? _prefs;

  Future<SharedPreferences> _ensure() async =>
      _prefs ??= await SharedPreferences.getInstance();

  // ------------------------------------------------------------- library ---

  Future<List<Book>> loadBooks() async {
    final prefs = await _ensure();
    final raw = prefs.getString(_kBooks);
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .map((e) => Book.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> saveBooks(List<Book> books) async {
    final prefs = await _ensure();
    await prefs.setString(
      _kBooks,
      jsonEncode(books.map((b) => b.toJson()).toList()),
    );
  }

  Future<void> upsertBook(Book book) async {
    final books = await loadBooks();
    final idx = books.indexWhere((b) => b.id == book.id);
    if (idx >= 0) {
      books[idx] = book;
    } else {
      books.add(book);
    }
    await saveBooks(books);
  }

  Future<void> removeBook(String id) async {
    final books = await loadBooks();
    books.removeWhere((b) => b.id == id);
    await saveBooks(books);
    final prefs = await _ensure();
    // Drop cache, glossary, notes and flags for this book.
    final prefixes = [
      '$_cachePrefix$id.',
      '$_glossaryPrefix$id',
      '$_notesPrefix$id',
      '$_flagsPrefix$id.',
    ];
    final keys = prefs
        .getKeys()
        .where((k) => prefixes.any((p) => k.startsWith(p)))
        .toList();
    for (final k in keys) {
      await prefs.remove(k);
    }
  }

  // ------------------------------------------------------------------ llm ---

  Future<LlmConfig> loadLlmConfig() async {
    final prefs = await _ensure();
    return LlmConfig(
      baseUrl: prefs.getString(_kLlmBaseUrl) ?? 'https://api.openai.com/v1',
      apiKey: prefs.getString(_kLlmApiKey) ?? '',
      model: prefs.getString(_kLlmModel) ?? 'gpt-4o-mini',
      targetLanguageName: prefs.getString(_kTargetLang) ?? 'Vietnamese',
      chunkCharBudget: prefs.getInt(_kChunkCharBudget) ?? 4000,
      chunkMaxParagraphs: prefs.getInt(_kChunkMaxParagraphs) ?? 4,
      nonFiction: prefs.getBool(_kNonFiction) ?? false,
    );
  }

  Future<void> saveLlmConfig(LlmConfig config) async {
    final prefs = await _ensure();
    await prefs.setString(_kLlmBaseUrl, config.baseUrl);
    await prefs.setString(_kLlmApiKey, config.apiKey);
    await prefs.setString(_kLlmModel, config.model);
    await prefs.setString(_kTargetLang, config.targetLanguageName);
    await prefs.setInt(_kChunkCharBudget, config.chunkCharBudget);
    await prefs.setInt(_kChunkMaxParagraphs, config.chunkMaxParagraphs);
    await prefs.setBool(_kNonFiction, config.nonFiction);
  }

  // ------------------------------------------------- per-book translation ---

  /// Per-book glossary. Terms are masked to `{gN}` tokens client-side before
  /// text is sent to the model, so nothing leaves the device unmasked.
  Future<Glossary> loadGlossary(String bookId) async {
    final prefs = await _ensure();
    final raw = prefs.getString('$_glossaryPrefix$bookId');
    if (raw == null || raw.isEmpty) return Glossary.empty;
    try {
      return Glossary.fromJson(jsonDecode(raw) as List<dynamic>);
    } catch (_) {
      return Glossary.empty;
    }
  }

  Future<void> saveGlossary(String bookId, Glossary glossary) async {
    final prefs = await _ensure();
    final key = '$_glossaryPrefix$bookId';
    if (glossary.isEmpty) {
      await prefs.remove(key);
    } else {
      await prefs.setString(key, jsonEncode(glossary.toJson()));
    }
  }

  /// User-maintained reading notes for a book, sent as translation context.
  Future<String> loadNotes(String bookId) async {
    final prefs = await _ensure();
    return prefs.getString('$_notesPrefix$bookId') ?? '';
  }

  Future<void> saveNotes(String bookId, String notes) async {
    final prefs = await _ensure();
    final key = '$_notesPrefix$bookId';
    if (notes.trim().isEmpty) {
      await prefs.remove(key);
    } else {
      await prefs.setString(key, notes);
    }
  }

  /// Paragraph ids flagged by the translation validator ("needs review").
  Future<List<String>> loadFlags(String bookId, String chapterId) async {
    final prefs = await _ensure();
    final raw = prefs.getString('$_flagsPrefix$bookId.$chapterId');
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.whereType<String>().toList();
      }
      return const [];
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveFlags(
      String bookId, String chapterId, List<String> ids) async {
    final prefs = await _ensure();
    final key = '$_flagsPrefix$bookId.$chapterId';
    if (ids.isEmpty) {
      await prefs.remove(key);
    } else {
      await prefs.setString(key, jsonEncode(ids));
    }
  }

  // -------------------------------------------------------------- reader ---

  Future<bool> loadAutoTranslate() async =>
      (await _ensure()).getBool(_kAutoTranslate) ?? false;

  Future<void> saveAutoTranslate(bool value) async =>
      (await _ensure()).setBool(_kAutoTranslate, value);

  Future<bool> loadShowNotes() async =>
      (await _ensure()).getBool(_kShowNotes) ?? true;

  Future<void> saveShowNotes(bool value) async =>
      (await _ensure()).setBool(_kShowNotes, value);

  Future<double> loadFontSize() async =>
      (await _ensure()).getDouble(_kFontSize) ?? 18;

  Future<void> saveFontSize(double value) async =>
      (await _ensure()).setDouble(_kFontSize, value);

  Future<double> loadLineHeight() async =>
      (await _ensure()).getDouble(_kLineHeight) ?? 1.6;

  Future<void> saveLineHeight(double value) async =>
      (await _ensure()).setDouble(_kLineHeight, value);

  Future<String> loadFontFamily() async =>
      (await _ensure()).getString(_kFontFamily) ?? 'serif';

  Future<void> saveFontFamily(String value) async =>
      (await _ensure()).setString(_kFontFamily, value);

  Future<String> loadReadTheme() async =>
      (await _ensure()).getString(_kReadTheme) ?? 'dark';

  Future<void> saveReadTheme(String value) async =>
      (await _ensure()).setString(_kReadTheme, value);

  Future<String> loadPageView() async =>
      (await _ensure()).getString(_kPageView) ?? 'single';

  Future<void> savePageView(String value) async =>
      (await _ensure()).setString(_kPageView, value);

  Future<double> loadMargins() async =>
      (await _ensure()).getDouble(_kMargins) ?? 20.0;

  Future<void> saveMargins(double value) async =>
      (await _ensure()).setDouble(_kMargins, value);

  Future<String> loadBilingualMode() async =>
      (await _ensure()).getString(_kBilingualMode) ?? 'off';

  Future<void> saveBilingualMode(String value) async =>
      (await _ensure()).setString(_kBilingualMode, value);

  // --------------------------------------------------------------- cache ---

  /// Cache key is scoped per book + chapter + target language + model.
  /// [glossarySig] is a short signature of the glossary contents; it is
  /// appended when non-empty so that editing the glossary invalidates
  /// cached translations that were produced with the old terms.
  String cacheKey(
    String bookId,
    String chapterId,
    LlmConfig config, {
    String glossarySig = '',
  }) =>
      '$_cachePrefix$bookId.$chapterId.${config.targetLanguageName}.${config.model}'
      '${glossarySig.isEmpty ? '' : '.$glossarySig'}';

  Future<Map<String, TranslationResult>?> loadCachedTranslations(
    String bookId,
    String chapterId,
    LlmConfig config, {
    String glossarySig = '',
  }) async {
    final prefs = await _ensure();
    final raw =
        prefs.getString(cacheKey(bookId, chapterId, config, glossarySig: glossarySig));
    if (raw == null) return null;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return map.map((k, v) => MapEntry(
            k,
            TranslationResult(
              paragraphId: k,
              translation: (v as Map<String, dynamic>)['t'] as String,
              note: v['n'] as String?,
            ),
          ));
    } catch (_) {
      return null;
    }
  }

  Future<void> saveCachedTranslations(
    String bookId,
    String chapterId,
    LlmConfig config,
    Map<String, TranslationResult> translations, {
    String glossarySig = '',
  }) async {
    final prefs = await _ensure();
    final map = translations.map((k, v) => MapEntry(
          k,
          {'t': v.translation, 'n': v.note},
        ));
    await prefs.setString(
      cacheKey(bookId, chapterId, config, glossarySig: glossarySig),
      jsonEncode(map),
    );
  }
}
