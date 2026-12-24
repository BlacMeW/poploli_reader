import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models/models.dart';
import 'style_rules.dart';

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
    String? context,
  }) async {
    if (!config.isConfigured) {
      throw const LlmException(
        'AI provider is not configured. Open Settings to set the Base URL and model.',
      );
    }
    if (paragraphs.isEmpty) return const {};

    final ids = paragraphs.keys.toList();
    final lines = paragraphs.entries
        .map((e) => '<p id="${e.key}">${_escape(e.value)}</p>')
        .join('\n');

    final myTarget = isBurmese(config.targetLanguageName);
    const myFluency =
        '- Write natural, fluent Burmese: Burmese word order, clear wording, smooth readable sentences — '
        'never word-for-word translation-ese.\n';

    final systemPrompt =
        '''
You are a professional literary translator inside an ebook reader.
Translate the user's paragraphs into ${config.targetLanguageName}.

Rules:
- ${config.styleRules.isEmpty ? styleRulesFor(config.targetLanguageName, BookKind.fiction) : config.styleRules}
${myTarget ? myFluency : ''}- Keep names and terms consistent across the batch.
- Do NOT add commentary outside the JSON output.
- Respond with ONLY a JSON array, no markdown fences.
- Return exactly ${paragraphs.length} items — one per input paragraph, in the same order. Never merge, skip or split paragraphs.
- Each element: {"id": "<the same id>", "translation": "<translated text"${includeNotes ? ', "note": "<short grammar/word note in ${config.targetLanguageName} or empty string>"' : ''}}
''';

    final contextBlock = (context != null && context.trim().isNotEmpty)
        ? 'For terminology and tone consistency, here is the previous '
              'translation (do NOT translate it again):\n"""\n${context.trim()}\n"""\n\n'
        : '';

    final userPrompt =
        '${contextBlock}Translate these paragraphs. Return a JSON array with exactly ${ids.length} objects (one per paragraph), ids: ${ids.join(', ')}\n\n$lines';

    final content = await _chat(
      config: config,
      messages: [
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': userPrompt},
      ],
    );

    return _parseTranslationResponse(content, ids);
  }

  /// Verifies that the provider is reachable and the model works by asking
  /// for a tiny completion. Returns a short human-readable summary.
  Future<String> testConnection({required LlmConfig config}) async {
    if (!config.isConfigured) {
      throw const LlmException(
        'AI provider is not configured. Open Settings to set the Base URL and model.',
      );
    }
    final content = await _chat(
      config: config,
      messages: [
        {'role': 'user', 'content': 'Reply with the single word: ready'},
      ],
    );
    return content.trim();
  }

  /// Lists the model ids available at the provider via the standard
  /// `GET /models` endpoint. Only the Base URL is required — unlike the
  /// chat endpoints, the model id itself may be empty (local providers
  /// like oMLX discover their models through this call).
  Future<List<String>> listModels({required LlmConfig config}) async {
    final base = config.baseUrl.trim();
    if (base.isEmpty) {
      throw const LlmException(
        'Set the Base URL first (e.g. http://localhost:8000/v1 for oMLX).',
      );
    }
    final normalized = base.endsWith('/')
        ? base.substring(0, base.length - 1)
        : base;
    final url = '$normalized/models';

    final key = config.apiKey.trim();
    final headers = <String, String>{
      'Accept': 'application/json',
      if (key.isNotEmpty) 'Authorization': 'Bearer $key',
    };

    http.Response response;
    try {
      response = await _http
          .get(Uri.parse(url), headers: headers)
          .timeout(const Duration(seconds: 30));
    } catch (e) {
      throw LlmException(
        'Network error contacting AI provider: $e\n'
        'Is the local server running? Try `omlx serve` and make sure the Base URL ends with /v1.',
      );
    }

    if (response.statusCode != 200) {
      throw LlmException(
        'AI provider returned ${response.statusCode}: ${_shortError(response.body)}',
      );
    }

    try {
      final json = jsonDecode(response.body) as Map<String, dynamic>;
      final data = json['data'] as List<dynamic>?;
      if (data == null) {
        throw const LlmException('AI provider response had no "data" field.');
      }
      final ids =
          data
              .map(
                (item) => item is Map<String, dynamic>
                    ? item['id']?.toString()
                    : null,
              )
              .whereType<String>()
              .where((id) => id.isNotEmpty)
              .toSet()
              .toList()
            ..sort();
      return ids;
    } on LlmException {
      rethrow;
    } catch (e) {
      throw LlmException('Failed to parse model list: $e');
    }
  }

  /// Drafts per-book reading notes from [userPrompt] (built by
  /// `notesDraftPrompt`). Returns raw model output; the caller cleans it with
  /// `cleanNotesDraft`.
  Future<String> draftBookNotes({
    required LlmConfig config,
    required String userPrompt,
  }) => _chat(
    config: config,
    messages: [
      {
        'role': 'system',
        'content':
            'You draft concise reading notes that help a reader understand a book they are about to read. '
            'You write plain prose or short bullet points only — no headings, no markdown fences, no commentary about yourself.',
      },
      {'role': 'user', 'content': userPrompt},
    ],
  );

  /// Ask a free-form question about a passage (interactive explanation).
  Future<String> askAboutPassage({
    required LlmConfig config,
    required String passage,
    required String question,
  }) async {
    if (!config.isConfigured) {
      throw const LlmException(
        'AI provider is not configured. Open Settings to set the Base URL and model.',
      );
    }
    final content = await _chat(
      config: config,
      messages: [
        {
          'role': 'system',
          'content':
              'You are a helpful reading companion inside an ebook reader. Answer the user\'s question about the given passage concisely, in the same language as the question. If the question is about meaning, also offer a natural translation into ${config.targetLanguageName} when helpful.',
        },
        {
          'role': 'user',
          'content': 'Passage:\n"""\n$passage\n"""\n\nQuestion: $question',
        },
      ],
    );
    return content;
  }

  /// The meanings of [words] in the target language, asked for as one numbered
  /// list, which translation-only models follow too. Words the reply skips are
  /// left out.
  Future<Map<String, String>> translateWords({
    required LlmConfig config,
    required List<String> words,
  }) async {
    final list = [for (final (i, word) in words.indexed) '${i + 1}. $word']
        .join('\n');
    final content = await _chat(
      config: config,
      messages: [
        {
          'role': 'user',
          'content':
              'Translate each line into ${config.targetLanguageName}. Keep the '
              'same numbering, one line each.\n\n$list',
        },
      ],
    );
    final meanings = <String, String>{};
    final numbered = RegExp(r'^\s*(\d+)\s*[.)။၊]\s*(.+)$', multiLine: true);
    for (final match in numbered.allMatches(content)) {
      final i = int.parse(match[1]!) - 1;
      final meaning = stripMarkup(match[2]!);
      if (i >= 0 && i < words.length && meaning.isNotEmpty) {
        meanings[words[i]] = meaning;
      }
    }
    return meanings;
  }

  Future<String> _chat({
    required LlmConfig config,
    required List<Map<String, String>> messages,
  }) async {
    final base = config.baseUrl.trim();
    final normalized = base.endsWith('/')
        ? base.substring(0, base.length - 1)
        : base;
    final url = '$normalized/chat/completions';

    final key = config.apiKey.trim();
    final headers = <String, String>{
      'Content-Type': 'application/json',
      // The API key is optional; omit the header entirely for local
      // providers (oMLX/Ollama) so no malformed "Bearer " auth is sent.
      if (key.isNotEmpty) 'Authorization': 'Bearer $key',
    };

    http.Response response;
    try {
      response = await _http
          .post(
            Uri.parse(url),
            headers: headers,
            body: jsonEncode({
              'model': config.model.trim(),
              'messages': messages,
              'temperature': 0.3,
            }),
          )
          .timeout(const Duration(seconds: 90));
    } catch (e) {
      throw LlmException('Network error contacting AI provider: $e');
    }

    if (response.statusCode == 409) {
      throw LlmException(
        'The server could not load this model (HTTP 409). The model files are '
        'likely incompatible with the installed oMLX version. Pick a different '
        'model in Settings or update oMLX.',
      );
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
      final idSet = ids.toSet();
      final results = <String, TranslationResult>{};
      for (final item in decoded) {
        if (item is! Map<String, dynamic>) continue;
        final rawId = item['id']?.toString();
        final translation = item['translation']?.toString();
        if (translation == null) continue;
        final note = item['note']?.toString();
        // Trust the returned id only when it matches a paragraph we
        // actually asked for; weaker models renumber or hallucinate ids,
        // which previously produced translations keyed by ids no UI element
        // knows about (chapter then looked "not translated").
        final id = (rawId != null && idSet.contains(rawId)) ? rawId : null;
        if (id != null) {
          results[id] = TranslationResult(
            paragraphId: id,
            translation: translation,
            note: (note == null || note.isEmpty) ? null : note,
          );
        }
      }
      // Fall back: positionally map any paragraphs the id-matching pass
      // missed (model ignored ids, returned foreign ids, or omitted items).
      if (results.length < ids.length && decoded.isNotEmpty) {
        for (var i = 0; i < decoded.length && i < ids.length; i++) {
          if (results.containsKey(ids[i])) continue;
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
      throw LlmException(
        'Failed to parse translation JSON: $e\nRaw: ${_shortError(content)}',
      );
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

  /// Longest wait for the reply to start, and between two chunks of it.
  static const _streamTimeout = Duration(seconds: 45);
  static const _streamTotalTimeout = Duration(seconds: 90);

  /// Streams a single-paragraph translation over SSE and returns the full
  /// [TranslationResult] once generation finishes. [onDelta], when provided,
  /// receives the accumulated raw text after each chunk so the UI can show a
  /// typewriter preview. Returns partial text early when [stopped] turns true.
  /// Falls back to the non-streaming path when the server rejects streaming.
  Future<TranslationResult> translateOneStreaming({
    required LlmConfig config,
    required String id,
    required String sentence,
    bool includeNotes = false,
    String? context,
    void Function(String)? onDelta,
    bool Function()? stopped,
  }) async {
    if (!config.isConfigured) {
      throw const LlmException(
        'AI provider is not configured. Open Settings to set the Base URL and model.',
      );
    }

    final rules = config.styleRules.isEmpty
        ? styleRulesFor(config.targetLanguageName, BookKind.fiction)
        : config.styleRules;
    final buffer = StringBuffer()
      ..writeln(
        'Translate the following passage into ${config.targetLanguageName}.',
      );
    buffer
      ..writeln()
      ..writeln('STYLE RULES (follow them exactly):')
      ..writeln(rules);
    if (isBurmese(config.targetLanguageName)) {
      buffer.writeln(
        '- My fluency level is beginner: for every natural-sounding '
        'compound, idiom or literary phrase, add a short everyday '
        'Burmese explanation in parentheses.',
      );
    }
    if (context != null && context.trim().isNotEmpty) {
      buffer
        ..writeln()
        ..writeln(
          'For terminology and tone consistency, here is the '
          'previous translation (do NOT translate it again):',
        )
        ..writeln('"""')
        ..writeln(context.trim())
        ..writeln('"""');
    }
    buffer
      ..writeln()
      ..writeln(
        'Respond with the translation as plain text only — no '
        'markdown, no code fences, no commentary, no HTML or <p> tags.',
      )
      ..writeln(
        'Write the Burmese text directly in Burmese script; never '
        'transliterate it into Latin letters.',
      )
      ..writeln()
      ..writeln('<p id="$id">')
      ..writeln(_escape(sentence))
      ..writeln('</p>');
    if (includeNotes) {
      buffer.writeln();
      buffer.writeln(
        'Below the translation, on a new line starting with ---, add one '
        'short note (1-2 sentences) on tone, cultural context, or an '
        'untranslatable wordplay.',
      );
    }
    final prompt = buffer.toString();

    final base = config.baseUrl.trim();
    final uri = Uri.parse(
      '${base.endsWith('/') ? base.substring(0, base.length - 1) : base}'
      '/chat/completions',
    );
    final key = config.apiKey.trim();
    final headers = <String, String>{
      'Content-Type': 'application/json',
      if (key.isNotEmpty) 'Authorization': 'Bearer $key',
    };
    final request = http.Request('POST', uri)
      ..headers.addAll(headers)
      ..body = jsonEncode({
        'model': config.model.trim(),
        'messages': [
          {
            'role': 'system',
            'content': 'You are a professional literary translator inside an ebook reader.',
          },
          {'role': 'user', 'content': prompt},
        ],
        'temperature': 0.3,
        'stream': true,
      });

    http.StreamedResponse response;
    try {
      response = await _http.send(request).timeout(_streamTimeout);
    } on TimeoutException {
      throw const LlmException('The AI provider did not answer in time.');
    } catch (_) {
      // Never connected: fall back to the non-streaming request.
      return _translateOneFallback(config: config, id: id, prompt: prompt);
    }

    if (response.statusCode == 409) {
      // Model-not-loaded: surface the same error as the non-streaming path.
      await response.stream.drain<void>().catchError((_) {});
      throw LlmException(
        'The server could not load this model (HTTP 409). On oMLX the model '
        'file or cache may be missing. Try loading it again from the '
        'server dashboard, or pick a different model in Settings.',
      );
    }
    if (response.statusCode == 400) {
      // Server rejected the streaming request: fall back to the plain one.
      await response.stream.drain<void>().catchError((_) {});
      return _translateOneFallback(config: config, id: id, prompt: prompt);
    }
    if (response.statusCode != 200) {
      final body = await response.stream.bytesToString().timeout(
        const Duration(seconds: 90),
      );
      throw LlmException(
        'AI provider returned ${response.statusCode}: ${_shortError(body)}',
      );
    }

    final accumulated = await readSseDeltas(
      response.stream.timeout(_streamTimeout),
      onDelta: onDelta == null
          ? null
          : (t) => onDelta(stripMarkup(includeNotes ? splitNote(t).$1 : t)),
      stopped: stopped,
      maxDuration: _streamTotalTimeout,
    );
    if (stripMarkup(accumulated).isEmpty) {
      throw const LlmException(
        'The AI did not return a translation. Tap the paragraph to retry.',
      );
    }

    final (translation, note) = includeNotes
        ? splitNote(accumulated)
        : (accumulated, null);
    return TranslationResult(
      paragraphId: id,
      translation: stripMarkup(translation),
      note: note == null ? null : stripMarkup(note),
    );
  }

  /// Non-streaming retry used when the server does not accept streaming.
  Future<TranslationResult> _translateOneFallback({
    required LlmConfig config,
    required String id,
    required String prompt,
  }) async {
    final content = await _chat(
      config: config,
      messages: [
        {
          'role': 'system',
          'content': 'You are a professional literary translator inside an ebook reader.',
        },
        {'role': 'user', 'content': prompt},
      ],
    );
    // The streaming prompt asks for plain text, but a model may still answer
    // with the batch JSON shape.
    TranslationResult? parsed;
    if (content.contains('"translation"')) {
      parsed = _parseTranslationResponse(content, [id])[id];
    }
    final translation = stripMarkup(parsed?.translation ?? content);
    if (translation.isEmpty) {
      throw const LlmException(
        'The AI did not return a translation. Tap the paragraph to retry.',
      );
    }
    return TranslationResult(
      paragraphId: id,
      translation: translation,
      note: parsed?.note,
    );
  }

  /// Parses a server-sent-events body, calling [onDelta] with the accumulated
  /// text after each `choices[0].delta.content` and returning it at
  /// `data: [DONE]` (or early once [stopped] turns true). A server that ignores
  /// `stream: true` and answers with a plain JSON or text body is tolerated.
  /// Stream errors propagate, so a dropped connection is never mistaken for a
  /// finished translation.
  static Future<String> readSseDeltas(
    Stream<List<int>> byteStream, {
    void Function(String accumulated)? onDelta,
    bool Function()? stopped,
    Duration? maxDuration,
  }) async {
    final stopwatch = maxDuration == null ? null : (Stopwatch()..start());
    final accumulated = StringBuffer();
    // The body as received, kept only until the first `data:` line shows up.
    final raw = StringBuffer();
    var sawData = false;
    // Not `await for`: leaving it early awaits the cancel, which can hang.
    final finished = Completer<void>();
    late final StreamSubscription<String> subscription;
    void finish([Object? error, StackTrace? trace]) {
      if (finished.isCompleted) return;
      unawaited(subscription.cancel());
      if (error == null) {
        finished.complete();
      } else {
        finished.completeError(error, trace);
      }
    }

    subscription = utf8.decoder
        .bind(byteStream)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (finished.isCompleted) return;
            if (!line.startsWith('data:')) {
              if (!sawData) raw.writeln(line);
              return;
            }
            sawData = true;
            final payload = line.substring(5).trim();
            if (payload == '[DONE]') return finish();
            final content = _choiceContent(payload);
            if (content != null && content.isNotEmpty) {
              accumulated.write(content);
              onDelta?.call(accumulated.toString());
            }
            if (stopped != null && stopped()) return finish();
            if (stopwatch != null && stopwatch.elapsed >= maxDuration!) {
              return finish(
                const LlmException('The AI provider did not finish in time.'),
              );
            }
          },
          onError: finish,
          onDone: finish,
        );
    await finished.future;
    if (sawData) return accumulated.toString();

    final body = raw.toString().trim();
    final start = body.toLowerCase();
    if (start.startsWith('<!doctype') || start.startsWith('<html')) {
      throw const LlmException(
        'The AI provider returned a web page instead of a reply. Check the '
        'Base URL in Settings.',
      );
    }
    final text = _choiceContent(body) ?? body;
    if (text.isNotEmpty) onDelta?.call(text);
    return text;
  }

  /// `choices[0].delta.content` or `.message.content` of a JSON chunk, or null
  /// when [payload] is not such a chunk.
  static String? _choiceContent(String payload) {
    try {
      final json = jsonDecode(payload);
      if (json is! Map) return null;
      final choices = json['choices'];
      if (choices is! List || choices.isEmpty) return null;
      final choice = choices.first;
      if (choice is! Map) return null;
      final part = choice['delta'] ?? choice['message'];
      final content = part is Map ? part['content'] : null;
      return content is String ? content : null;
    } on FormatException {
      return null; // Keep-alives and other non-JSON data lines.
    }
  }

  /// A `---` (or longer, or `***`) rule, or a `Note:` line. Models do not keep
  /// to the exact layout asked for, so it may share a line with the text.
  static final _noteMark = RegExp(
    r'\s*(?:-{3,}|\*{3,}|(?<=\n)[ \t*]*note[ \t*]*[:：][*]*)\s*',
    caseSensitive: false,
  );

  /// Splits a reply into the translation and the note below it, if any.
  static (String, String?) splitNote(String reply) {
    // A mark at the very start is part of the text, not a separator.
    for (final mark in _noteMark.allMatches(reply)) {
      if (mark.start == 0) continue;
      final note = reply.substring(mark.end).trim();
      return (reply.substring(0, mark.start), note.isEmpty ? null : note);
    }
    // Hide a separator that is still being typed.
    return (reply.replaceFirst(RegExp(r'\n[ \t]*[-*]{1,2}$'), ''), null);
  }

  /// Removes the markup a model echoes back from the prompt (`<p id="…">`,
  /// code fences, HTML entities). Also drops a tag that is still being typed,
  /// so it never flashes in the streaming preview.
  static String stripMarkup(String text) => text
      .replaceAll(RegExp(r'```[a-zA-Z]*'), '')
      .replaceAll(
        RegExp(r'</?(p|div|span|br|html|body)\b[^<>]*>', caseSensitive: false),
        '',
      )
      .replaceFirst(
        RegExp(r'<(/?(p|div|span|br)?|/?(p|div|span|br)\s[^<>]*)$'),
        '',
      )
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&')
      .trim();
}

class LlmException implements Exception {
  final String message;
  const LlmException(this.message);
  @override
  String toString() => message;
}
