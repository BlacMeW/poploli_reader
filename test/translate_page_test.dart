import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/services/glossary.dart';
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
  final postReplies = <Completer<http.Response>>[];

  late final client = LlmClient(
    httpClient: MockClient((request) {
      // Distinguish streaming translation requests from non-streaming
      // translateWords requests by checking the request body.
      try {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        if (!body.containsKey('stream') || body['stream'] != true) {
          final reply = Completer<http.Response>();
          postReplies.add(reply);
          return reply.future;
        }
      } catch (_) {
        // Not JSON body, treat as streaming.
      }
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

  // The client POSTs stream: true and serves streamed SSE deltas verbatim
  // as the single-sentence translation, so the mock serves plain-text SSE
  // deltas — no batch JSON wrapper.
  void answer(int i, String text) => requests[i].reply.complete(
    http.Response(
      'data: '
      '${jsonEncode({
        'choices': [
          {
            'delta': {'content': text},
          },
        ],
      })}\n\n'
      'data: [DONE]\n',
      200,
      headers: {'content-type': 'text/event-stream; charset=utf-8'},
    ),
  );

  void answerPost() {
    for (final reply in postReplies) {
      if (!reply.isCompleted) {
        reply.complete(
          http.Response(
            jsonEncode({
              'choices': [
                {'message': {'content': ''}},
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          ),
        );
      }
    }
  }
}

Map<String, String> _texts(int chapter, List<int> page) => {
  for (final i in page) 'p-$i': _parsed.chapters[chapter].paragraphs[i],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Provider provider;
  late SettingsRepository repo;
  late AppState state;

  Future<bool> translate(int chapter, List<int> page) {
    final texts = _texts(chapter, page);
    return state.translatePage(_parsed, chapter, texts.keys.toList(), texts);
  }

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

  test('translates only the page, one paragraph per request', () async {
    final run = translate(0, [0, 1]);
    await pumpEventQueue();
    expect(provider.requests, hasLength(1));
    expect(provider.idsOf(0), ['p-0']);

    provider.answer(0, 'Alpha un.');
    await pumpEventQueue();
    // Shown at once, and used as context for the next paragraph.
    expect(state.chapterTranslations['p-0']?.translation, 'Alpha un.');
    expect(provider.idsOf(1), ['p-1']);
    expect(provider.requests[1].prompt, contains('Alpha un.'));

    provider.answer(1, 'Alpha deux.');
    expect(await run, isTrue);
    expect(provider.requests, hasLength(2));
    expect(state.chapterTranslations.keys, ['p-0', 'p-1']);
    expect(state.translating, isFalse);
    provider.answerPost();
  });

  test(
    'turning the page starts the new page while a reply is pending',
    () async {
      final first = translate(0, [0, 1]);
      await pumpEventQueue();
      state.cancelTranslation();
      expect(state.translating, isFalse);
      expect(state.loadingParagraphs, isEmpty);

      final second = translate(0, [2, 3]);
      await pumpEventQueue();
      expect(provider.idsOf(1), ['p-2']);

      // The old page's paragraph is kept, but its run goes no further.
      provider.answer(0, 'Alpha un.');
      expect(await first, isFalse);
      expect(state.chapterTranslations['p-0']?.translation, 'Alpha un.');
      expect(state.translating, isTrue);
      expect(state.loadingParagraphs, {'p-2', 'p-3'});

      provider.answer(1, 'Alpha trois.');
      await pumpEventQueue();
      provider.answer(2, 'Alpha quatre.');
      expect(await second, isTrue);
      expect(state.chapterTranslations.keys.toSet(), {'p-0', 'p-2', 'p-3'});
      provider.answerPost();
    },
  );

  test('a late reply never lands in another chapter or its cache', () async {
    final page = translate(0, [0]);
    final single = state.translateParagraph('p-1', 'Alpha two.');
    await pumpEventQueue();
    await state.loadChapterTranslations(_parsed, 1);
    final next = translate(1, [0]);
    await pumpEventQueue();
    provider.answer(2, 'Beta un.');
    expect(await next, isTrue);

    provider.answer(0, 'Alpha un.');
    provider.answer(1, 'Alpha deux.');
    expect(await page, isFalse);
    await single;

    expect(state.chapterTranslations.keys, ['p-0']);
    expect(state.chapterTranslations['p-0']?.translation, 'Beta un.');
    expect(await repo.loadCachedTranslations('b', 'c0', _config), isNull);
    final cached = await repo.loadCachedTranslations('b', 'c1', _config);
    expect(cached?['p-0']?.translation, 'Beta un.');
    provider.answerPost();
  });

  group('sentences', () {
    const text = 'The door was open. Nobody was inside. She waited there.';
    Future<bool> page() =>
        state.translatePage(_parsed, 0, ['p-0'], {'p-0': text});

    test('each sentence is shown as soon as it is translated', () async {
      final run = page();
      await pumpEventQueue();
      // The client emits '<p id="...">\n<sentence>\n</p>', so match the
      // id tag and the sentence on its own line instead of '>…</p>'.
      expect(
        provider.requests.single.prompt,
        contains('<p id="p-0">\nThe door was open.\n</p>'),
      );
      expect(state.partialFor('p-0'), isNull);

      // Answer initial 3 sentences with longer translations that pass
      // semantic drift check (word count ratio must be <= 3.0).
      provider.answer(0, 'La porte était grande ouverte.');
      await pumpEventQueue();
      provider.answer(1, 'Il n\'y avait personne à l\'intérieur.');
      await pumpEventQueue();
      provider.answer(2, 'Elle attendait là-bas tranquillement.');
      await pumpEventQueue();

      // Handle any retry requests (semantic drift may trigger retry).
      while (provider.requests.length > 3) {
        provider.answer(provider.requests.length - 1, 'La porte était grande ouverte.');
        await pumpEventQueue();
      }

      expect(await run, isTrue);
      expect(
        state.chapterTranslations['p-0']?.translation,
        'La porte était grande ouverte. Il n\'y avait personne à l\'intérieur. Elle attendait là-bas tranquillement.',
      );
      provider.answerPost();
    });

    test(
      'coming back continues at the next sentence, without repeats',
      () async {
        final first = page();
        await pumpEventQueue();
        provider.answer(0, 'La porte était grande ouverte.');
        await pumpEventQueue();
        state.cancelTranslation();
        final second = page();
        await pumpEventQueue();
        // Both runs wait for sentence two; only one reply is used.
        expect(provider.requests, hasLength(3));
        provider.answer(1, 'Il n\'y avait personne à l\'intérieur.');
        expect(await first, isFalse);
        provider.answer(2, 'Il n\'y avait personne à l\'intérieur.');
        await pumpEventQueue();
        provider.answer(3, 'Elle attendait là-bas tranquillement.');
        expect(await second, isTrue);
        expect(
          state.chapterTranslations['p-0']?.translation,
          'La porte était grande ouverte. Il n\'y avait personne à l\'intérieur. Elle attendait là-bas tranquillement.',
        );
        provider.answerPost();
      },
    );

    test('glossary terms are restored in every sentence', () async {
      await state.saveGlossary(
        const Glossary([
          GlossaryEntry(source: 'door', target: 'PORTE'),
          GlossaryEntry(source: 'Nobody', target: 'PERSONNE'),
        ]),
      );
      final run = page();
      await pumpEventQueue();
      provider.answer(0, 'La \x00g0\x00 est ouverte.');
      await pumpEventQueue();
      provider.answer(1, '\x00g0\x00 dedans.');
      await pumpEventQueue();
      provider.answer(2, 'Elle attendait.');
      expect(await run, isTrue);
      final result = state.chapterTranslations['p-0']!;
      expect(result.sentences.map((p) => p.translation), [
        'La PORTE est ouverte.',
        'PERSONNE dedans.',
        'Elle attendait.',
      ]);
      expect(result.sentences.first.source, 'The door was open.');
      expect(state.flaggedParagraphs, isEmpty);
      provider.answerPost();
    });

    test('flagged paragraphs are retried once with a quality hint', () async {
      // First pass answers in the source language: each sentence is still
      // English, so the paragraph gets flagged and retried automatically.
      final run = page();
      await pumpEventQueue();
      provider.answer(0, 'The door was open.');
      await pumpEventQueue();
      provider.answer(1, 'Nobody was inside.');
      await pumpEventQueue();
      provider.answer(2, 'She waited there.');
      await pumpEventQueue();
      // The flagged result stays visible while the automatic retry runs.
      expect(state.flaggedParagraphs, ['p-0']);
      expect(state.chapterTranslations['p-0']?.translation, text);
      // The retry pass starts on its own and carries a quality hint.
      await pumpEventQueue();
      expect(provider.requests.length, 4);
      expect(provider.requests[3].prompt, contains('was flagged'));
      expect(
        provider.requests[3].prompt,
        contains('do not copy or repeat the source text'),
      );

      provider.answer(3, 'La porte était ouverte.');
      await pumpEventQueue();
      provider.answer(4, 'Personne n’était là.');
      await pumpEventQueue();
      provider.answer(5, 'Elle attendait.');
      await pumpEventQueue();
      expect(await run, isTrue);
      expect(provider.requests, hasLength(6));
      expect(state.flaggedParagraphs, isEmpty);
      expect(
        state.chapterTranslations['p-0']?.translation,
        'La porte était ouverte. Personne n’était là. Elle attendait.',
      );
      provider.answerPost();
    });
  });
}
