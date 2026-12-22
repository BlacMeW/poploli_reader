import 'package:flutter_test/flutter_test.dart';
import 'package:poploli_reader/models/models.dart';

void main() {
  group('Book serialization', () {
    test('toJson/fromJson round-trips all fields', () {
      final book = Book(
        id: 'id-1',
        title: 'The Little Prince',
        author: 'Antoine de Saint-Exupéry',
        filePath: '/tmp/book.epub',
        format: BookFormat.epub,
        addedAt: DateTime(2026, 1, 2, 3, 4, 5),
        lastReadProgress: 0.42,
      );

      final restored = Book.fromJson(book.toJson());

      expect(restored.id, book.id);
      expect(restored.title, book.title);
      expect(restored.author, book.author);
      expect(restored.filePath, book.filePath);
      expect(restored.format, book.format);
      expect(restored.addedAt, book.addedAt);
      expect(restored.lastReadProgress, book.lastReadProgress);
    });

    test('toJson/fromJson handles null author', () {
      final book = Book(
        id: 'id-2',
        title: 'Unknown',
        filePath: '/tmp/book.txt',
        format: BookFormat.txt,
        addedAt: DateTime.now(),
      );

      final restored = Book.fromJson(book.toJson());

      expect(restored.author, isNull);
      expect(restored.format, BookFormat.txt);
    });
  });

  group('FontFamily', () {
    test('fromName maps known values', () {
      expect(FontFamily.fromName('serif'), FontFamily.serif);
      expect(FontFamily.fromName('sans'), FontFamily.sans);
    });

    test('fromName falls back to serif for unknown values', () {
      expect(FontFamily.fromName('comics'), FontFamily.serif);
      expect(FontFamily.fromName(''), FontFamily.serif);
    });

    test('name field matches stored string values', () {
      expect(FontFamily.serif.name, 'serif');
      expect(FontFamily.sans.name, 'sans');
    });
  });

  group('BookChapter', () {
    test('paragraphCount reflects paragraphs length', () {
      final chapter = BookChapter(
        id: 'c1',
        title: 'Chapter 1',
        paragraphs: ['a', 'b', 'c'],
      );
      expect(chapter.paragraphCount, 3);
    });
  });

  group('LlmConfig', () {
    test('isConfigured requires baseUrl and model, key is optional', () {
      const base = LlmConfig(
        baseUrl: '',
        apiKey: '',
        model: '',
        targetLanguageName: 'Vietnamese',
      );
      expect(base.isConfigured, isFalse);

      expect(
        const LlmConfig(
          baseUrl: 'https://api.openai.com/v1',
          apiKey: 'k',
          model: 'm',
          targetLanguageName: 'Vietnamese',
        ).isConfigured,
        isTrue,
      );

      // Local providers (oMLX/Ollama) work without any API key.
      expect(
        const LlmConfig(
          baseUrl: 'http://localhost:8000/v1',
          apiKey: '',
          model: 'llama3.1',
          targetLanguageName: 'Vietnamese',
        ).isConfigured,
        isTrue,
      );

      expect(
        const LlmConfig(
          baseUrl: '',
          apiKey: 'k',
          model: 'm',
          targetLanguageName: 'Vietnamese',
        ).isConfigured,
        isFalse,
      );

      expect(
        const LlmConfig(
          baseUrl: 'https://x',
          apiKey: '',
          model: '',
          targetLanguageName: 'Vietnamese',
        ).isConfigured,
        isFalse,
      );
    });
  });
}
