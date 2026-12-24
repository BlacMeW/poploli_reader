import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/services/llm_client.dart';
import 'package:poploli_reader/services/settings_repository.dart';
import 'package:poploli_reader/services/translation_validators.dart';
import 'package:poploli_reader/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _config = LlmConfig(
  baseUrl: 'http://localhost:8000/v1',
  apiKey: '',
  model: 'test-model',
  targetLanguageName: 'French',
);

const _source = 'The old harbour was quiet that evening.';

const _parsed = ParsedBook(
  title: 'Book',
  chapters: [
    BookChapter(id: 'c0', title: 'One', paragraphs: [_source]),
  ],
);

final _book = Book(
  id: 'b',
  title: 'Book',
  filePath: '/nonexistent/book.txt',
  format: BookFormat.txt,
  addedAt: DateTime(2026),
);

/// The English source echoed back: for a Latin-script target this validates
/// as [Issue.untranslated] and nothing else (no numbers, short text).
const _bad = _source;

/// Completely different words: validates clean for the French target.
const _good = 'Le vieux port etait calme ce soir.';

/// A provider whose replies are released by the test, one request at a time.
class _Provider {
  final requests = <({String prompt, Completer<http.Response> reply})>[];

  late final client = LlmClient(
    httpClient: MockClient((request) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final messages = body['messages'] as List;
      final reply = Completer<http.Response>();
      requests.add((prompt: messages.last['content'] as String, reply: reply));
      return reply.future;
    }),
  );

  List<String> idsOf(int i) => [
    for (final m in RegExp('<p id="([^"]+)">').allMatches(requests[i].prompt))
      m.group(1)!,
  ];

  // The client POSTs stream: true and returns the streamed text verbatim as
  // the single-sentence translation, so the mock serves an SSE delta whose
  // content is the plain translation text itself (no batch JSON wrapper).
  void answer(int i, String text) => requests[i].reply.complete(
    http.Response(
      'data: '
      '${jsonEncode({'choices': [{'delta': {'content': text}}]})}\n\n'
      'data: [DONE]\n',
      200,
      headers: {'content-type': 'text/event-stream; charset=utf-8'},
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Provider provider;
  late SettingsRepository repo;
  late AppState state;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    provider = _Provider();
    repo = SettingsRepository();
    state = AppState(repo: repo, llm: provider.client);
    await state.saveLlmConfig(_config);
    // Sets the current book; the file itself is not needed here.
    await state.openBook(_book);
    await state.loadChapterTranslations(_parsed, 0);
  });

  /// Runs the first translation pass. A bad answer triggers the automatic
  /// retry, so two requests (both bad) are released here.
  Future<void> translateFlagged() async {
    final done = state.translatePage(_parsed, 0, ['p-0'], {'p-0': _source});
    await pumpEventQueue();
    provider.answer(0, _bad);
    await pumpEventQueue();
    provider.answer(1, _bad);
    await done;
    expect(state.flaggedParagraphs, contains('p-0'));
    expect(state.issuesFor('p-0'), [Issue.untranslated]);
  }

  test(
    'the retry replaces the translation when the new result is clean',
    () async {
      await translateFlagged();

      // The manual retry issues one more request; a clean answer is adopted.
      final adopted = state.retryTranslationQuality('p-0', _source);
      await pumpEventQueue();
      expect(provider.requests, hasLength(3));
      provider.answer(2, _good);
      expect(await adopted, isTrue);

      expect(state.chapterTranslations['p-0']?.translation, _good);
      expect(state.issuesFor('p-0'), isEmpty);
      expect(state.flaggedParagraphs, isNot(contains('p-0')));
      expect(state.loadingParagraphs, isNot(contains('p-0')));
    },
  );

  test(
    'the retry keeps the stored translation when the new result is worse',
    () async {
      await translateFlagged();

      // The retry answers with the same problem again: not adopted, and the
      // flagged paragraph keeps its stored text and its issues.
      final adopted = state.retryTranslationQuality('p-0', _source);
      await pumpEventQueue();
      provider.answer(2, _bad);
      expect(await adopted, isFalse);

      expect(state.chapterTranslations['p-0']?.translation, _bad);
      expect(state.flaggedParagraphs, contains('p-0'));
      expect(state.issuesFor('p-0'), [Issue.untranslated]);
      expect(state.loadingParagraphs, isNot(contains('p-0')));
    },
  );

  test('the retry carries the flagged issues as a quality hint', () async {
    await translateFlagged();

    final adopted = state.retryTranslationQuality('p-0', _source);
    await pumpEventQueue();
    expect(provider.requests, hasLength(3));
    // The hint names the issue that got the paragraph flagged.
    expect(provider.requests[2].prompt, contains(Issue.untranslated.label));
    provider.answer(2, _good);
    expect(await adopted, isTrue);
  });

  test(
    'the retry is a no-op when the paragraph has no stored issues',
    () async {
      expect(await state.retryTranslationQuality('p-0', _source), isFalse);
      expect(provider.requests, isEmpty);
    },
  );

  test('an unflagged retry adopts a clean retranslation', () async {
    // First pass validates clean, so p-0 is stored but not flagged.
    final done = state.translatePage(_parsed, 0, ['p-0'], {'p-0': _source});
    await pumpEventQueue();
    provider.answer(0, _good);
    await done;
    expect(state.flaggedParagraphs, isEmpty);
    expect(state.chapterTranslations['p-0']?.translation, _good);

    // Retrying without stored issues needs allowUnflagged; the clean-ish
    // answer below validates clean and is adopted.
    final retried = state.retryTranslationQuality(
      'p-0',
      _source,
      allowUnflagged: true,
    );
    await pumpEventQueue();
    expect(provider.requests, hasLength(2));
    provider.answer(1, _good);
    expect(await retried, isTrue);
    expect(state.flaggedParagraphs, isEmpty);
    expect(state.loadingParagraphs, isNot(contains('p-0')));
  });

  test(
    'an unflagged retry keeps the stored translation on a bad answer',
    () async {
      final done = state.translatePage(_parsed, 0, ['p-0'], {'p-0': _source});
      await pumpEventQueue();
      provider.answer(0, _good);
      await done;
      expect(state.flaggedParagraphs, isEmpty);

      // The second attempt echoes the source: it is not clean, so the
      // stored good translation survives and nothing gets flagged.
      final retried = state.retryTranslationQuality(
        'p-0',
        _source,
        allowUnflagged: true,
      );
      await pumpEventQueue();
      provider.answer(1, _bad);
      expect(await retried, isFalse);
      expect(state.chapterTranslations['p-0']?.translation, _good);
      expect(state.flaggedParagraphs, isEmpty);
      expect(state.issuesFor('p-0'), isEmpty);
      expect(state.loadingParagraphs, isNot(contains('p-0')));
    },
  );

  test('the retry is a no-op with empty text', () async {
    // Give the paragraph a stored, flagged translation first.
    await translateFlagged();
    expect(await state.retryTranslationQuality('p-0', '   '), isFalse);
    // Only the two automatic-pass requests ran.
    expect(provider.requests, hasLength(2));
  });

  test(
    'a retry that fixes the paragraph also works after a kept attempt',
    () async {
      await translateFlagged();

      // First manual retry: still broken, kept.
      final kept = state.retryTranslationQuality('p-0', _source);
      await pumpEventQueue();
      provider.answer(2, _bad);
      expect(await kept, isFalse);

      // Second manual retry: fixed, adopted.
      final adopted = state.retryTranslationQuality('p-0', _source);
      await pumpEventQueue();
      expect(provider.requests, hasLength(4));
      provider.answer(3, _good);
      expect(await adopted, isTrue);
      expect(state.chapterTranslations['p-0']?.translation, _good);
      expect(state.flaggedParagraphs, isNot(contains('p-0')));
    },
  );
}
