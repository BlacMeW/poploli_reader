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
}
