import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/services/llm_client.dart';

/// Minimal OpenAI-compatible chat completion chunk for [content].
String _sseChunk(String content) => jsonEncode({
  'choices': [
    {
      'delta': {'content': content},
    },
  ],
});

/// Builds a byte stream from [lines], chopped into fixed-size byte chunks so
/// that chunk boundaries land mid-line and even mid multi-byte UTF-8
/// characters. This exercises the decoder's cross-chunk buffering.
Stream<List<int>> _chopBytes(List<String> lines, {int chunkSize = 7}) {
  final encoded = utf8.encode('${lines.join('\n')}\n');
  final chunks = <List<int>>[];
  for (var i = 0; i < encoded.length; i += chunkSize) {
    final end = i + chunkSize;
    chunks.add(encoded.sublist(i, end > encoded.length ? encoded.length : end));
  }
  return Stream<List<int>>.fromIterable(chunks);
}

/// An [http.Client] whose [send] returns scripted [http.StreamedResponse]s.
/// Each queued factory is used once, in order.
class _FakeStreamClient extends http.BaseClient {
  _FakeStreamClient(this._handlers);

  final List<http.StreamedResponse Function(http.Request request)> _handlers;
  final List<http.Request> requests = [];

  static http.StreamedResponse sse(
    List<String> lines, {
    int status = 200,
    int chunkSize = 7,
  }) {
    return http.StreamedResponse(
      _chopBytes(lines, chunkSize: chunkSize),
      status,
      headers: {'content-type': 'text/event-stream'},
    );
  }

  static http.StreamedResponse json(http.Response response) {
    return http.StreamedResponse(
      Stream.value(response.bodyBytes),
      response.statusCode,
      request: http.Request('POST', Uri.parse('http://x')),
      headers: response.headers,
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    expect(request, isA<http.Request>());
    final req = request as http.Request;
    requests.add(req);
    expect(_handlers, isNotEmpty, reason: 'unexpected extra HTTP call');
    return _handlers.removeAt(0)(req);
  }
}

const _config = LlmConfig(
  baseUrl: 'http://localhost:8000/v1',
  apiKey: 'sk-test',
  model: 'test-model',
  targetLanguageName: 'Japanese',
);

void main() {
  group('LlmClient.readSseDeltas', () {
    test('accumulates delta.content across chopped byte chunks', () async {
      final deltas = <String>[];
      final result = await LlmClient.readSseDeltas(
        _chopBytes([
          'data: ${_sseChunk('Hello')}',
          'data: ${_sseChunk(' world')}',
          'data: [DONE]',
        ]),
        onDelta: deltas.add,
      );

      expect(result, 'Hello world');
      expect(deltas, ['Hello', 'Hello world']);
    });

    test('survives chunk boundaries mid multi-byte UTF-8 character', () async {
      // chunkSize 7 makes the boundary land inside the multi-byte glyphs.
      final result = await LlmClient.readSseDeltas(
        _chopBytes([
          'data: ${_sseChunk('မင်္ဂလာပါ')}',
          'data: [DONE]',
        ], chunkSize: 3),
      );
      expect(result, 'မင်္ဂလာပါ');
    });

    test('skips comments, non-data lines and unparseable JSON', () async {
      final result = await LlmClient.readSseDeltas(
        _chopBytes([
          ': keep-alive comment',
          'event: ping',
          '',
          'data: not-json-at-all',
          'data: ${_sseChunk('ok')}',
          'data: [DONE]',
          'data: ${_sseChunk('ignored after done')}',
        ]),
      );
      expect(result, 'ok');
    });

    test(
      'falls back to message.content for non-streaming-shaped chunks',
      () async {
        final result = await LlmClient.readSseDeltas(
          _chopBytes([
            'data: ${jsonEncode({
              'choices': [
                {
                  'message': {'content': 'compat'},
                },
              ],
            })}',
            'data: [DONE]',
          ]),
        );
        expect(result, 'compat');
      },
    );

    test(
      'stops early when stopped() returns true, returns partial text',
      () async {
        final controller = StreamController<List<int>>();
        unawaited(() async {
          controller.add(utf8.encode('data: ${_sseChunk('part1')}\n'));
          // StreamController has no flush(); add() delivers async.
          controller.add(utf8.encode('data: ${_sseChunk('part2')}\n'));
          // StreamController has no flush(); add() delivers async.
          controller.add(utf8.encode('data: ${_sseChunk('part3')}\n'));
          await controller.close();
        }());

        final result = await LlmClient.readSseDeltas(
          controller.stream,
          // Stop as soon as the first delta has been applied.
          stopped: () => true,
        );

        expect(result, 'part1');
        await controller.close();
      },
    );
  });

  group('markup and broken replies', () {
    test('echoed tags and entities are removed, also while typing', () async {
      final client = LlmClient(
        httpClient: _FakeStreamClient([
          (req) => _FakeStreamClient.sse([
            'data: ${_sseChunk('<p id="p1">Tom &amp; ')}',
            'data: ${_sseChunk('Jerry</')}',
            'data: ${_sseChunk('p>')}',
            'data: [DONE]',
          ]),
        ]),
      );
      final deltas = <String>[];
      final result = await client.translateOneStreaming(
        config: _config,
        id: 'p1',
        sentence: 'Tom & Jerry',
        onDelta: deltas.add,
      );
      expect(result.translation, 'Tom & Jerry');
      expect(deltas, ['Tom &', 'Tom & Jerry', 'Tom & Jerry']);
    });

    test('the note is split off however the model lays it out', () {
      for (final reply in [
        'text\n---\nabout it',
        'text\r\n --- \r\nabout it',
        'text --- about it',
        'text\n**Note:** about it',
      ]) {
        final (translation, note) = LlmClient.splitNote(reply);
        expect(translation.trim(), 'text', reason: reply);
        expect(note, 'about it', reason: reply);
      }
      expect(LlmClient.splitNote('text\n--'), ('text', null));
      expect(LlmClient.splitNote('a well-known fact'), (
        'a well-known fact',
        null,
      ));
    });

    test('a plain JSON reply yields its content, not the JSON', () async {
      final result = await LlmClient.readSseDeltas(
        _chopBytes([
          '{',
          '"choices": [{"message": {"content": "plain"}}]',
          '}',
        ]),
      );
      expect(result, 'plain');
    });

    test('a web page is not a translation', () async {
      await expectLater(
        LlmClient.readSseDeltas(_chopBytes(['<!DOCTYPE html>', '<html>'])),
        throwsA(isA<LlmException>()),
      );
    });

    test('a dropped connection is an error, not a short translation', () async {
      Stream<List<int>> dropped() async* {
        yield utf8.encode('data: ${_sseChunk('half')}\n');
        throw http.ClientException('connection closed');
      }

      await expectLater(
        LlmClient.readSseDeltas(dropped()),
        throwsA(isA<http.ClientException>()),
      );
    });
  });

  group('LlmClient.translateOneStreaming', () {
    test('throws when the provider is not configured', () async {
      final client = LlmClient();
      await expectLater(
        client.translateOneStreaming(
          config: const LlmConfig(
            baseUrl: '',
            apiKey: '',
            model: '',
            targetLanguageName: 'Japanese',
          ),
          id: 'p1',
          sentence: 'Hello.',
        ),
        throwsA(isA<LlmException>()),
      );
    });

    test('streams SSE deltas and returns the assembled translation', () async {
      final fake = _FakeStreamClient([
        (req) => _FakeStreamClient.sse([
          'data: ${_sseChunk('ဟုတ်')}',
          'data: ${_sseChunk('ပြီ။')}',
          'data: [DONE]',
        ]),
      ]);
      final client = LlmClient(httpClient: fake);

      final deltas = <String>[];
      final result = await client.translateOneStreaming(
        config: _config,
        id: 'p1',
        sentence: 'Hello there.',
        onDelta: deltas.add,
      );

      expect(result.paragraphId, 'p1');
      expect(result.translation, 'ဟုတ်ပြီ။');
      expect(deltas, ['ဟုတ်', 'ဟုတ်ပြီ။']);
      // Stream flag, auth header and chat endpoint all set correctly.
      expect(
        fake.requests.single.url.toString(),
        'http://localhost:8000/v1/chat/completions',
      );
      expect(fake.requests.single.headers['Authorization'], 'Bearer sk-test');
      expect(fake.requests.single.body, contains('"stream":true'));
      expect(fake.requests.single.body, contains('Hello there.'));
      client.dispose();
      fake.close();
    });

    test('splits translation and note on the --- separator', () async {
      final fake = _FakeStreamClient([
        (req) => _FakeStreamClient.sse([
          'data: ${_sseChunk(' translated')}',
          'data: ${_sseChunk('\n---\nA formal register.')} ',
          'data: [DONE]',
        ]),
      ]);
      final client = LlmClient(httpClient: fake);

      final result = await client.translateOneStreaming(
        config: _config,
        id: 'p1',
        sentence: 'source',
        includeNotes: true,
      );

      expect(result.translation, 'translated');
      expect(result.note, 'A formal register.');
      client.dispose();
      fake.close();
    });

    test(
      'falls back to non-streaming request when server rejects stream',
      () async {
        // First call: server responds 400 to the streaming request.
        // Second call: classic non-streaming chat completion.
        final fake = _FakeStreamClient([
          (req) => _FakeStreamClient.sse([], status: 400),
          (req) => _FakeStreamClient.json(
            http.Response(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'content':
                          '[{"id":"p1","translation":" fallback works"}]',
                    },
                  },
                ],
              }),
              200,
            ),
          ),
        ]);
        final client = LlmClient(httpClient: fake);

        var streamDeltas = 0;
        final result = await client.translateOneStreaming(
          config: _config,
          id: 'p1',
          sentence: 'source',
          onDelta: (_) => streamDeltas++,
        );

        expect(result.translation, 'fallback works');
        expect(streamDeltas, 0);
        expect(fake.requests.length, 2);
        expect(fake.requests.first.body, contains('"stream":true'));
        expect(fake.requests.last.body, isNot(contains('"stream":true')));
        client.dispose();
        fake.close();
      },
    );

    test('throws when the streamed response contains no content', () async {
      final fake = _FakeStreamClient([
        (req) => _FakeStreamClient.sse(['data: [DONE]']),
      ]);
      final client = LlmClient(httpClient: fake);

      await expectLater(
        client.translateOneStreaming(
          config: _config,
          id: 'p1',
          sentence: 'source',
        ),
        throwsA(
          isA<LlmException>().having(
            (e) => e.message,
            'message',
            contains('did not return a translation'),
          ),
        ),
      );
      client.dispose();
      fake.close();
    });
  });
}
