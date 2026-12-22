import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';

/// Client for OpenAI-compatible chat completion APIs (OpenAI, Groq,
/// OpenRouter, Ollama, LM Studio, etc.).
class LlmClient {
  final http.Client _http;

  LlmClient({http.Client? httpClient}) : _http = httpClient ?? http.Client();

  /// Translate a list of paragraphs into [config.targetLanguageName].
  ///
  /// The model must return strict JSON: an array of objects with keys
  /// `id`, `translation` and optional `note`.
  Future<Map<String, TranslationResult>> translateBatch({
    required LlmConfig config,
    required Map<String, String> paragraphs, // id -> text
    bool includeNotes = true,
  }) async {
    if (!config.isConfigured) {
      throw const LlmException('AI provider is not configured. Open Settings to add your API key.');
    }
    if (paragraphs.isEmpty) return const {};

    final ids = paragraphs.keys.toList();
    final lines = paragraphs.entries
        .map((e) => '<p id="${e.key}">${_escape(e.value)}</p>')
        .join('\n');

    final systemPrompt = '''
You are a professional literary translator inside an ebook reader.
Translate the user's paragraphs into ${config.targetLanguageName}.

Rules:
- Preserve the meaning, tone and style of the original literary text.
- Keep names and terms consistent across the batch.
- Do NOT add commentary outside the JSON output.
- Respond with ONLY a JSON array, no markdown fences.
- Each element: {"id": "<the same id>", "translation": "<translated text"${includeNotes ? ', "note": "<short grammar/word note in ${config.targetLanguageName} or empty string>"' : ''}}
''';

    final userPrompt =
        'Translate these paragraphs. Return a JSON array with one object per paragraph, ids: ${ids.join(', ')}\n\n$lines';

    final content = await _chat(
      config: config,
      messages: [
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': userPrompt},
      ],
    );

    return _parseTranslationResponse(content, ids);
  }

  /// Ask a free-form question about a passage (interactive explanation).
  Future<String> askAboutPassage({
    required LlmConfig config,
    required String passage,
    required String question,
  }) async {
    if (!config.isConfigured) {
      throw const LlmException('AI provider is not configured. Open Settings to add your API key.');
    }
    final content = await _chat(
      config: config,
      messages: [
        {
          'role': 'system',
          'content':
              'You are a helpful reading companion inside an ebook reader. Answer the user\'s question about the given passage concisely, in the same language as the question. If the question is about meaning, also offer a natural translation into ${config.targetLanguageName} when helpful.'
        },
        {
          'role': 'user',
          'content': 'Passage:\n"""\n$passage\n"""\n\nQuestion: $question'
        },
      ],
    );
    return content;
  }

  Future<String> _chat({
    required LlmConfig config,
    required List<Map<String, String>> messages,
  }) async {
    final base = config.baseUrl.trim();
    final normalized = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    final url = '$normalized/chat/completions';

    http.Response response;
    try {
      response = await _http.post(
        Uri.parse(url),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer ${config.apiKey.trim()}',
        },
        body: jsonEncode({
          'model': config.model.trim(),
          'messages': messages,
          'temperature': 0.3,
        }),
      ).timeout(const Duration(seconds: 90));
    } catch (e) {
      throw LlmException('Network error contacting AI provider: $e');
    }

    if (response.statusCode != 200) {
      throw LlmException(
        'AI provider returned ${response.statusCode}: ${_shortError(response.body)}',
      );
    }

    try {
      final json = jsonDecode(response.body) as Map<String, dynamic>;
      final choices = json['choices'] as List<dynamic>?;
      if (choices == null || choices.isEmpty) {
        throw const LlmException('AI provider returned no choices.');
      }
      final message = (choices.first as Map<String, dynamic>)['message'];
      final content = (message as Map<String, dynamic>)['content'] as String?;
      if (content == null || content.isEmpty) {
        throw const LlmException('AI provider returned empty content.');
      }
      return content;
    } on LlmException {
      rethrow;
    } catch (e) {
      throw LlmException('Failed to parse AI response: $e');
    }
  }

  Map<String, TranslationResult> _parseTranslationResponse(
    String content,
    List<String> ids,
  ) {
    // Strip possible markdown fences.
    var cleaned = content.trim();
    final fence = RegExp(r'^```(?:json)?\s*|\s*```$', multiLine: true);
    cleaned = cleaned.replaceAll(fence, '').trim();

    // Extract the outermost JSON array if there is extra prose.
    final start = cleaned.indexOf('[');
    final end = cleaned.lastIndexOf(']');
    if (start >= 0 && end > start) {
      cleaned = cleaned.substring(start, end + 1);
    }

    try {
      final decoded = jsonDecode(cleaned);
      if (decoded is! List) {
        throw const LlmException('AI response is not a JSON array.');
      }
      final results = <String, TranslationResult>{};
      for (final item in decoded) {
        if (item is! Map<String, dynamic>) continue;
        final id = item['id']?.toString();
        final translation = item['translation']?.toString();
        if (id == null || translation == null) continue;
        final note = item['note']?.toString();
        results[id] = TranslationResult(
          paragraphId: id,
          translation: translation,
          note: (note == null || note.isEmpty) ? null : note,
        );
      }
      // Fall back: if the model ignored ids, map positionally.
      if (results.isEmpty && decoded.isNotEmpty) {
        for (var i = 0; i < decoded.length && i < ids.length; i++) {
          final item = decoded[i];
          if (item is Map<String, dynamic>) {
            final translation = item['translation']?.toString();
            if (translation != null) {
              results[ids[i]] = TranslationResult(
                paragraphId: ids[i],
                translation: translation,
                note: item['note']?.toString(),
              );
            }
          } else if (item is String) {
            results[ids[i]] = TranslationResult(
              paragraphId: ids[i],
              translation: item,
            );
          }
        }
      }
      return results;
    } catch (e) {
      if (e is LlmException) rethrow;
      throw LlmException('Failed to parse translation JSON: $e\nRaw: ${_shortError(content)}');
    }
  }

  static String _shortError(String s) {
    const max = 300;
    return s.length <= max ? s : '${s.substring(0, max)}…';
  }

  static String _escape(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');

  void dispose() => _http.close();
}

class LlmException implements Exception {
  final String message;
  const LlmException(this.message);
  @override
  String toString() => message;
}
