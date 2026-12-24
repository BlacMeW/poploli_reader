/// Book format supported by the reader.
enum BookFormat { epub, txt }

/// Typography choices for the reading view.
enum FontFamily {
  // "serif" and "sans-serif" are real families on Android only; elsewhere an
  // installed font has to be named, or the choice changes nothing.
  serif('serif', ['Georgia', 'Times New Roman', 'Noto Serif', 'serif']),
  sans('sans', ['Helvetica Neue', 'Segoe UI', 'Roboto', 'sans-serif']);

  final String name;

  /// Fonts to use, best first.
  final List<String> families;

  const FontFamily(this.name, this.families);

  static FontFamily fromName(String value) =>
      FontFamily.values.firstWhere((f) => f.name == value, orElse: () => serif);
}

/// Metadata for an imported ebook.
class Book {
  final String id;
  final String title;
  final String? author;
  final String filePath;
  final BookFormat format;
  final DateTime addedAt;
  final double lastReadProgress; // 0..1

  const Book({
    required this.id,
    required this.title,
    this.author,
    required this.filePath,
    required this.format,
    required this.addedAt,
    this.lastReadProgress = 0,
  });

  Book copyWith({
    String? title,
    String? author,
    String? filePath,
    BookFormat? format,
    double? lastReadProgress,
  }) {
    return Book(
      id: id,
      title: title ?? this.title,
      author: author ?? this.author,
      filePath: filePath ?? this.filePath,
      format: format ?? this.format,
      addedAt: addedAt,
      lastReadProgress: lastReadProgress ?? this.lastReadProgress,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'author': author,
    'filePath': filePath,
    'format': format.name,
    'addedAt': addedAt.toIso8601String(),
    'lastReadProgress': lastReadProgress,
  };

  factory Book.fromJson(Map<String, dynamic> json) => Book(
    id: json['id'] as String,
    title: json['title'] as String,
    author: json['author'] as String?,
    filePath: json['filePath'] as String,
    format: BookFormat.values.firstWhere(
      (f) => f.name == json['format'],
      orElse: () => BookFormat.txt,
    ),
    addedAt: DateTime.parse(json['addedAt'] as String),
    lastReadProgress: (json['lastReadProgress'] as num?)?.toDouble() ?? 0,
  );
}

/// A single chapter extracted from a book file.
class BookChapter {
  final String id;
  final String title;
  final List<String> paragraphs;

  /// Paragraph index -> zip entry name of an inline image rendered in place
  /// of text. The paragraph string itself stays empty for these slots.
  final Map<int, String> imageEntries;

  const BookChapter({
    required this.id,
    required this.title,
    required this.paragraphs,
    this.imageEntries = const {},
  });

  int get paragraphCount => paragraphs.length;
}

/// A parsed book with its chapters.
class ParsedBook {
  final String title;
  final String? author;
  final List<BookChapter> chapters;

  /// Zip entry name -> raw image bytes, for the inline images referenced by
  /// [BookChapter.imageEntries]. Empty for PDF/HTML books.
  final Map<String, List<int>> imageBytes;

  const ParsedBook({
    required this.title,
    this.author,
    required this.chapters,
    this.imageBytes = const {},
  });
}

/// Target language for translation.
class TargetLanguage {
  final String code; // e.g. 'vi', 'ja', 'fr'
  final String nativeName;
  final String englishName;

  const TargetLanguage(this.code, this.nativeName, this.englishName);
}

/// Configuration for the AI translation provider.
class LlmConfig {
  final String baseUrl; // e.g. https://api.openai.com/v1
  final String apiKey;
  final String model; // e.g. gpt-4o-mini
  final String targetLanguageName; // e.g. 'Vietnamese'

  /// The style rules for the system prompt (see `styleRulesFor`). Set per
  /// request from the open book, not saved with the provider settings.
  final String styleRules;

  const LlmConfig({
    required this.baseUrl,
    required this.apiKey,
    required this.model,
    required this.targetLanguageName,
    this.styleRules = '',
  });

  /// Whether the minimum settings needed to call the provider are present.
  /// The API key is optional — local providers like oMLX/Ollama don't need one.
  bool get isConfigured => baseUrl.trim().isNotEmpty && model.trim().isNotEmpty;

  LlmConfig copyWith({
    String? baseUrl,
    String? apiKey,
    String? model,
    String? targetLanguageName,
    String? styleRules,
  }) {
    return LlmConfig(
      baseUrl: baseUrl ?? this.baseUrl,
      apiKey: apiKey ?? this.apiKey,
      model: model ?? this.model,
      targetLanguageName: targetLanguageName ?? this.targetLanguageName,
      styleRules: styleRules ?? this.styleRules,
    );
  }
}

/// One source sentence with its translation.
typedef SentencePair = ({String source, String translation});

/// One translated paragraph plus optional extra info.
class TranslationResult {
  final String paragraphId;
  final String translation;
  final String? note; // optional explanation from the model

  /// The paragraph sentence by sentence, for the line-by-line view. Empty for
  /// translations cached before sentences were stored.
  final List<SentencePair> sentences;

  const TranslationResult({
    required this.paragraphId,
    required this.translation,
    this.note,
    this.sentences = const [],
  });
}
