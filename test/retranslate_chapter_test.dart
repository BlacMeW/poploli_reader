import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/services/llm_client.dart';
import 'package:poploli_reader/services/settings_repository.dart';
import 'package:poploli_reader/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _config = LlmConfig(
  baseUrl: 'http://localhost:8000/v1',
  apiKey: '',
  model: 'test-model',
  targetLanguageName: 'French',
);

const _parsed = ParsedBook(
  title: 'Book',
  chapters: [
    BookChapter(
      id: 'c0',
      title: 'One',
      paragraphs: ['Alpha one.', 'Alpha two.', 'Alpha three.', 'Alpha four.'],
    ),
    BookChapter(id: 'c1', title: 'Two', paragraphs: ['Beta one.', 'Beta two.']),
  ],
);

final _book = Book(
  id: 'b',
  title: 'Book',
  filePath: '/nonexistent/book.txt',
  format: BookFormat.txt,
  addedAt: DateTime(2026),
);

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

Map<String, String> _chapterTexts(int chapter) => {
  for (var i = 0; i < _parsed.chapters[chapter].paragraphs.length; i++)
    'p-$i': _parsed.chapters[chapter].paragraphs[i],
};

/// Mirrors the reader's retranslate action: clear the chapter's cached
/// translations, then run every paragraph through the translator again.
Future<bool> retranslate(AppState state, int chapter) async {
  final ids = _chapterTexts(chapter).keys.toList();
  await state.clearTranslations(ids);
  return state.translatePage(_parsed, chapter, ids, _chapterTexts(chapter));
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

  test('retranslating a chapter issues fresh requests and replaces text', () async {
    // First pass over the chapter.
    // NOTE: answers must satisfy the quality validators in
    // lib/services/translation_validators.dart — in particular `numbersMatch`,
    // which folds spelled-out number words in the source ("Alpha one.") to
    // digits ({1,2,3,4}). A flagged answer triggers the automatic
    // quality-retry pass in _translateSentences, issuing extra requests this
    // test never answers — hanging until the test times out.
    final first = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(i, 'alpha ${i + 1}');
    }
    expect(await first, isTrue);
    expect(state.chapterTranslations['p-0']?.translation, 'alpha 1');
    expect(provider.requests, hasLength(4));

    // Second pass must not be a no-op: fresh requests, new text.
    final second = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(4 + i, 'beta ${i + 1}');
    }
    expect(await second, isTrue);
    expect(state.chapterTranslations['p-0']?.translation, 'beta 1');
    expect(state.chapterTranslations['p-3']?.translation, 'beta 4');
    // The cached pass issued 4 requests, the retranslate issued 4 more.
    expect(provider.requests, hasLength(8));
    expect(provider.idsOf(4), ['p-0']);
    expect(state.translating, isFalse);
  });

  test('without clearing, translating the chapter again is a no-op', () async {
    final first = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(i, 'alpha ${i + 1}');
    }
    expect(await first, isTrue);

    // Skips every cached paragraph, so no new request is made.
    final ids = _chapterTexts(0).keys.toList();
    final again = state.translatePage(
      _parsed,
      0,
      ids,
      _chapterTexts(0),
    );
    await pumpEventQueue();
    expect(await again, isTrue);
    expect(provider.requests, hasLength(4));
    expect(state.chapterTranslations['p-0']?.translation, 'alpha 1');
  });

  test('retranslate of one chapter does not touch the other', () async {
    final first = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(i, 'alpha ${i + 1}');
    }
    expect(await first, isTrue);

    // Translate chapter 1 as well, then retranslate chapter 0 only.
    state.goToChapter(1);
    await state.loadChapterTranslations(_parsed, 1);
    final other = state.translatePage(
      _parsed,
      1,
      ['p-0', 'p-1'],
      {'p-0': 'Beta one.', 'p-1': 'Beta two.'},
    );
    await pumpEventQueue();
    // Chapter-1 answers carry digits 1 and 2: the source folds "Beta one."
    // / "Beta two." to digits {1}/{2}, so each sentence must keep its digit
    // or numbersMatch flags it (see the note in the first test).
    provider.answer(4, 'alpha un 1.');
    await pumpEventQueue();
    provider.answer(5, 'alpha deux 2.');
    expect(await other, isTrue);

    final second = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(6 + i, 'gamma ${i + 1}');
    }
    expect(await second, isTrue);
    expect(state.chapterTranslations['p-0']?.translation, 'gamma 1');
    expect(state.chapterTranslations['p-1']?.translation, 'gamma 2');
  });
}
