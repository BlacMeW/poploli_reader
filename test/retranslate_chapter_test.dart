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

  void answer(int i, String text) => requests[i].reply.complete(
    http.Response(
      jsonEncode({
        'choices': [
          {
            'message': {
              'content': jsonEncode([
                {'id': idsOf(i).single, 'translation': text},
              ]),
            },
          },
        ],
      }),
      200,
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
    final first = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(i, 'old $i');
    }
    expect(await first, isTrue);
    expect(state.chapterTranslations['p-0']?.translation, 'old 0');
    expect(provider.requests, hasLength(4));

    // Second pass must not be a no-op: fresh requests, new text.
    final second = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(4 + i, 'new $i');
    }
    expect(await second, isTrue);
    expect(state.chapterTranslations['p-0']?.translation, 'new 0');
    expect(state.chapterTranslations['p-3']?.translation, 'new 3');
    // The cached pass issued 4 requests, the retranslate issued 4 more.
    expect(provider.requests, hasLength(8));
    expect(provider.idsOf(4), ['p-0']);
    expect(state.translating, isFalse);
  });

  test('without clearing, translating the chapter again is a no-op', () async {
    final first = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(i, 'old $i');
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
    expect(state.chapterTranslations['p-0']?.translation, 'old 0');
  });

  test('retranslate of one chapter does not touch the other', () async {
    final first = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(i, 'old $i');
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
    provider.answer(4, 'beta un.');
    await pumpEventQueue();
    provider.answer(5, 'beta deux.');
    expect(await other, isTrue);

    final second = retranslate(state, 0);
    for (var i = 0; i < 4; i++) {
      await pumpEventQueue();
      provider.answer(6 + i, 'new $i');
    }
    expect(await second, isTrue);
    expect(state.chapterTranslations['p-0']?.translation, 'new 0');
    expect(state.chapterTranslations['p-1']?.translation, 'new 1');
  });
}
