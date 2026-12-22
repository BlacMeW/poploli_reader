import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/services/llm_client.dart';

void main() {
  const config = LlmConfig(
    baseUrl: 'http://localhost:8000/v1',
    apiKey: '',
    model: '',
    targetLanguageName: 'Japanese',
  );

  group('LlmClient.listModels', () {
    test('returns sorted, deduplicated model ids from the /models endpoint',
        () async {
      http.Request? capturedRequest;
      final client = LlmClient(
        httpClient: MockClient((request) async {
          capturedRequest = request;
          return http.Response(
            '{"data":[{"id":"model-b"},{"id":"model-a"},{"id":"model-b"}]}',
            200,
          );
        }),
      );

      final models = await client.listModels(config: config);

      expect(models, ['model-a', 'model-b']);
      expect(
        capturedRequest?.url,
        Uri.parse('http://localhost:8000/v1/models'),
      );
      expect(capturedRequest?.headers['Accept'], 'application/json');
      // No API key configured -> no Authorization header.
      expect(capturedRequest?.headers['Authorization'], isNull);
    });

    test('normalizes a trailing slash on the base URL', () async {
      http.Request? capturedRequest;
      final client = LlmClient(
        httpClient: MockClient((request) async {
          capturedRequest = request;
          return http.Response('{"data":[]}', 200);
        }),
      );

      final models = await client.listModels(
        config: config.copyWith(baseUrl: 'http://localhost:8000/v1/'),
      );

      expect(models, isEmpty);
      expect(
        capturedRequest?.url,
        Uri.parse('http://localhost:8000/v1/models'),
      );
    });

    test('sends the API key as a bearer token when configured', () async {
      http.Request? capturedRequest;
      final client = LlmClient(
        httpClient: MockClient((request) async {
          capturedRequest = request;
          return http.Response('{"data":[{"id":"m"}]}', 200);
        }),
      );

      await client.listModels(
        config: config.copyWith(apiKey: 'secret-key'),
      );

      expect(capturedRequest?.headers['Authorization'], 'Bearer secret-key');
    });

    test('throws LlmException when the Base URL is empty', () async {
      final client = LlmClient(httpClient: MockClient((_) async {
        return http.Response('{}', 200);
      }));

      expect(
        () => client.listModels(config: config.copyWith(baseUrl: '  ')),
        throwsA(
          isA<LlmException>().having(
            (e) => e.message,
            'message',
            contains('Set the Base URL'),
          ),
        ),
      );
    });

    test('throws LlmException with the status code on non-200 responses',
        () async {
      final client = LlmClient(
        httpClient: MockClient((_) async {
          return http.Response('not found', 404);
        }),
      );

      expect(
        () => client.listModels(config: config),
        throwsA(
          isA<LlmException>().having(
            (e) => e.message,
            'message',
            allOf(contains('404'), contains('not found')),
          ),
        ),
      );
    });

    test('suggests omlx serve when the server is unreachable', () async {
      final client = LlmClient(
        httpClient: MockClient((_) async {
          throw Exception('Connection refused');
        }),
      );

      expect(
        () => client.listModels(config: config),
        throwsA(
          isA<LlmException>().having(
            (e) => e.message,
            'message',
            allOf(contains('Network error'), contains('omlx serve')),
          ),
        ),
      );
    });

    test('throws LlmException when the response has no "data" field',
        () async {
      final client = LlmClient(
        httpClient: MockClient((_) async {
          return http.Response('{"models":[]}', 200);
        }),
      );

      expect(
        () => client.listModels(config: config),
        throwsA(
          isA<LlmException>().having(
            (e) => e.message,
            'message',
            contains('data'),
          ),
        ),
      );
    });

    test('throws LlmException when the body is not valid JSON', () async {
      final client = LlmClient(
        httpClient: MockClient((_) async {
          return http.Response('<html>gateway</html>', 200);
        }),
      );

      expect(
        () => client.listModels(config: config),
        throwsA(isA<LlmException>()),
      );
    });
  });

  group('LlmClient.translateBatch', () {
    // translateBatch requires a configured model (unlike listModels).
    const configuredConfig = LlmConfig(
      baseUrl: 'http://localhost:8000/v1',
      apiKey: '',
      model: 'test-model',
      targetLanguageName: 'Japanese',
    );

    LlmClient responding(String content) => LlmClient(
          httpClient: MockClient((_) async {
            // latin1 fallback: http.Response's String constructor rejects
            // non-ASCII bytes, so encode the JSON body as latin1 and rely
            // on the UTF-8 Content-Type header for the client to decode it.
            final body = jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': content},
                },
              ],
            });
            return http.Response(
                body, 200, headers: {'content-type': 'application/json'});
          }),
        );

    test('maps responses by requested id', () async {
      final client = responding('''
[{"id":"p-1","translation":"いち"},{"id":"p-2","translation":"に"}]''');

      final results = await client.translateBatch(
        config: configuredConfig,
        paragraphs: {'p-1': 'one', 'p-2': 'two'},
      );

      expect(results.keys, ['p-1', 'p-2']);
      expect(results['p-1']!.translation, 'いち');
      expect(results['p-2']!.translation, 'に');
    });

    test('falls back positionally when the model returns foreign ids',
        () async {
      // Regression: weaker models renumber or hallucinate ids. Previously
      // the results were keyed by unknown ids and the chapter appeared
      // "not translated" with no error shown.
      final client = responding('''
[{"id":"1","translation":"いち"},{"id":"2","translation":"に"}]''');

      final results = await client.translateBatch(
        config: configuredConfig,
        paragraphs: {'p-1': 'one', 'p-2': 'two'},
      );

      expect(results.keys, ['p-1', 'p-2']);
      expect(results['p-1']!.translation, 'いち');
      expect(results['p-2']!.translation, 'に');
    });

    test('fills gaps when the model omits some paragraphs', () async {
      final client = responding(
        '[{"id":"p-1","translation":"いち"},{"translation":"さん"}]',
      );

      final results = await client.translateBatch(
        config: configuredConfig,
        paragraphs: {'p-1': 'one', 'p-2': 'two', 'p-3': 'three'},
      );

      expect(results.keys, ['p-1', 'p-2']);
      expect(results['p-1']!.translation, 'いち');
      expect(results['p-2']!.translation, 'さん');
      // p-3 was never returned; app_state.dart surfaces an explicit
      // "tap to retry" error for paragraphs missing from a chunk.
      expect(results.containsKey('p-3'), isFalse);
    });

    test('prompt states the exact paragraph count to return', () async {
      String? capturedBody;
      final client = LlmClient(
        httpClient: MockClient((request) async {
          capturedBody = request.body;
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'role': 'assistant',
                    'content': '''
[{"id":"p-1","translation":"いち"},{"id":"p-2","translation":"に"}]''',
                  },
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      await client.translateBatch(
        config: configuredConfig,
        paragraphs: {'p-1': 'one', 'p-2': 'two'},
      );

      // Weaker models merge/skip paragraphs unless the prompt demands an
      // exact count. Both the system and user prompts must state it.
      final prompt = capturedBody ?? '';
      expect(prompt, contains('exactly 2 items'));
      expect(prompt, contains('exactly 2 objects'));
      expect(prompt, contains('p-1'));
      expect(prompt, contains('p-2'));
    });

    test('prompt tells the model never to merge or skip paragraphs', () async {
      String? capturedBody;
      final client = LlmClient(
        httpClient: MockClient((request) async {
          capturedBody = request.body;
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'role': 'assistant',
                    'content': '[{"id":"p-1","translation":"いち"}]',
                  },
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      await client.translateBatch(
        config: configuredConfig,
        paragraphs: {'p-1': 'one'},
      );

      expect(capturedBody ?? '', contains('Never merge, skip or split'));
    });
  });
}
