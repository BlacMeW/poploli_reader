import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/screens/reader_screen.dart';
import 'package:poploli_reader/services/llm_client.dart';
import 'package:poploli_reader/services/settings_repository.dart';
import 'package:poploli_reader/state/app_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('each sentence gets its translation right below it', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('line_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    const paragraph =
        'The door was open. Nobody was inside. She waited there. Rain fell all night.';
    final file = File('${dir.path}/books/b.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync(paragraph);

    final replies = <Completer<http.Response>>[];
    final postReplies = <Completer<http.Response>>[];
    final state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(
        httpClient: MockClient((request) {
          try {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            if (!body.containsKey('stream') || body['stream'] != true) {
              postReplies.add(Completer());
              return postReplies.last.future;
            }
          } catch (_) {}
          replies.add(Completer());
          return replies.last.future;
        }),
      ),
    );
    Future<void> answer(String text) async {
      replies.last.complete(
        http.Response(
          'data: '
          '${jsonEncode({'choices': [{'delta': {'content': text}}]})}\n\n'
          'data: [DONE]\n',
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    final book = Book(
      id: 'line',
      title: 'B',
      filePath: file.path,
      format: BookFormat.txt,
      addedAt: DateTime(2026),
    );
    await tester.runAsync(() async {
      await state.loadReaderPrefs();
      await state.saveLlmConfig(
        const LlmConfig(
          baseUrl: 'http://localhost:8000/v1',
          apiKey: '',
          model: 'm',
          targetLanguageName: 'French',
        ),
      );
      await state.openBook(book);
    });
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(home: ReaderScreen(book: book)),
      ),
    );
    await tester.pumpAndSettle();

    List<String> lines() {
      final found = <(double, String)>[
        for (final e in find.byType(SelectableText).evaluate())
          (
            tester.getTopLeft(find.byWidget(e.widget)).dy,
            (e.widget as SelectableText).data!,
          ),
        for (final e in find.text('Translating…').evaluate())
          (tester.getTopLeft(find.byWidget(e.widget)).dy, '…'),
      ]..sort((a, b) => a.$1.compareTo(b.$1));
      return [for (final f in found) f.$2];
    }

    expect(lines(), [paragraph]);
    await tester.tap(find.byTooltip('Translate this page'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(lines(), [
      'The door was open.',
      '…',
      'Nobody was inside. She waited there. Rain fell all night.',
    ]);

    await answer('Un.');
    expect(lines(), [
      'The door was open.',
      'Un.',
      'Nobody was inside.',
      '…',
      'She waited there. Rain fell all night.',
    ]);

    await answer('Deux.');
    await answer('Trois.');
    await answer('Quatre.');
    // Answer any leftover streaming reply.
    if (!replies.last.isCompleted) {
      replies.last.complete(
        http.Response(
          'data: '
          '${jsonEncode({'choices': [{'delta': {'content': ''}}]})}\n\n'
          'data: [DONE]\n',
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        ),
      );
    }
    // indexWords() fires a non-streaming POST after translation. Keep
    // pumping and answering until no new POST requests appear.
    for (int round = 0; round < 10; round++) {
      await tester.pumpAndSettle();
      if (postReplies.isEmpty) break;
      while (postReplies.isNotEmpty) {
        final reply = postReplies.removeAt(0);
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
    expect(lines(), [
      'The door was open.',
      'Un.',
      'Nobody was inside.',
      'Deux.',
      'She waited there.',
      'Trois.',
      'Rain fell all night.',
      'Quatre.',
    ]);
    expect(find.byTooltip('Re-translate this paragraph'), findsOneWidget);
  });
}
