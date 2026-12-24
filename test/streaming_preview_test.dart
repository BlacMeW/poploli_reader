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

String _sseLine(String content) =>
    'data: ${jsonEncode({
      'choices': [
        {
          'delta': {'content': content},
        },
      ],
    })}\n\n';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('AppState tracks concurrent streaming previews per paragraph', () async {
    SharedPreferences.setMockInitialValues({});
    final controllers = <String, StreamController<List<int>>>{};
    final state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(
        httpClient: MockClient.streaming((request, bodyStream) async {
          final body = jsonDecode(
            await utf8.decodeStream(bodyStream),
          ) as Map<String, dynamic>;
          final prompt = (body['messages'] as List).last['content'] as String;
          final id = RegExp('<p id="([^"]+)">').firstMatch(prompt)!.group(1)!;
          final controller = StreamController<List<int>>();
          controllers[id] = controller;
          return http.StreamedResponse(controller.stream, 200);
        }),
      ),
    );
    await state.saveLlmConfig(
      const LlmConfig(
        baseUrl: 'http://localhost:8000/v1',
        apiKey: '',
        model: 'm',
        targetLanguageName: 'French',
      ),
    );
    const parsed = ParsedBook(
      title: 'Book',
      chapters: [
        BookChapter(
          id: 'c0',
          title: 'One',
          paragraphs: ['First paragraph.', 'Second paragraph.'],
        ),
      ],
    );
    await state.openBook(
      Book(
        id: 'concurrent-stream',
        title: 'Book',
        filePath: '/nonexistent/book.txt',
        format: BookFormat.txt,
        addedAt: DateTime(2026),
      ),
    );
    await state.loadChapterTranslations(parsed, 0);

    final run = Future.wait([
      state.translateParagraph('p-0', 'First paragraph.'),
      state.translateParagraph('p-1', 'Second paragraph.'),
    ]);
    await pumpEventQueue();

    expect(controllers.keys, containsAll(['p-0', 'p-1']));

    controllers['p-0']!.add(utf8.encode(_sseLine('Prem')));
    await pumpEventQueue();
    controllers['p-1']!.add(utf8.encode(_sseLine('Deux')));
    await pumpEventQueue();

    expect(state.streamingFor('p-0'), 'Prem');
    expect(state.streamingFor('p-1'), 'Deux');

    controllers['p-0']!.add(utf8.encode('${_sseLine('ier.')}data: [DONE]\n'));
    await controllers['p-0']!.close();
    await pumpEventQueue();

    expect(state.streamingFor('p-0'), isNull);
    expect(state.streamingFor('p-1'), 'Deux');

    controllers['p-1']!.add(utf8.encode('${_sseLine('ième.')}data: [DONE]\n'));
    await controllers['p-1']!.close();

    await run;
    expect(state.streamingFor('p-0'), isNull);
    expect(state.streamingFor('p-1'), isNull);
    expect(state.chapterTranslations['p-0']?.translation, 'Premier.');
    expect(state.chapterTranslations['p-1']?.translation, 'Deuxième.');
  });

  testWidgets('two pages: a growing translation moves on to the right page', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1150, 680);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('stream_spread');
    addTearDown(() => dir.deleteSync(recursive: true));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    final file = File('${dir.path}/books/b.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        [for (var i = 0; i < 40; i++) 'Sentence $i is here.'].join(' '),
      );
    late StreamController<List<int>> controller;
    final state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(
        httpClient: MockClient.streaming((_, _) async {
          controller = StreamController<List<int>>();
          return http.StreamedResponse(controller.stream, 200);
        }),
      ),
    );
    final book = Book(
      id: 'spread',
      title: 'B',
      filePath: file.path,
      format: BookFormat.txt,
      addedAt: DateTime(2026),
    );
    await tester.runAsync(() async {
      await state.loadReaderPrefs();
      await state.setBilingualMode('interleaved');
      await state.setPageView('double');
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
    await tester.tap(find.byTooltip('Translate this page'));
    await tester.pump();
    // Let the progress banner finish opening: resizing the page lays it out
    // again by itself.
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 300));
    }

    final middle = 1150 / 2;
    // The source sentence after the one being typed.
    final following = find.textContaining('Sentence 1 is here.');
    expect(tester.getTopLeft(following).dx, lessThan(middle));

    // A translation far longer than a page column.
    controller.add(utf8.encode(_sseLine('mot ' * 600)));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.getTopLeft(following).dx, greaterThan(middle));
    await controller.close();
    state.cancelTranslation();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('turning the page keeps the translation running', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('stream_turn');
    addTearDown(() => dir.deleteSync(recursive: true));
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    final file = File('${dir.path}/books/b.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        [for (var i = 0; i < 40; i++) 'Paragraph $i is here.'].join('\n\n'),
      );
    final state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(
        httpClient: MockClient.streaming((_, _) async {
          return http.StreamedResponse(
            StreamController<List<int>>().stream,
            200,
          );
        }),
      ),
    );
    final book = Book(
      id: 'turn',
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
    await tester.tap(find.byTooltip('Translate this page'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(state.translating, isTrue);

    for (final label in ['Next', 'Previous']) {
      await tester.tap(find.text(label));
      await tester.pump(const Duration(milliseconds: 300));
      expect(state.translating, isTrue, reason: label);
    }
    state.cancelTranslation();
    // Lets the unanswered request time out.
    await tester.pump(const Duration(minutes: 5));
  });

  for (final mode in ['boxed', 'sideBySide']) {
    testWidgets('shows typing effect in $mode mode during SSE streaming', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final dir = Directory.systemTemp.createTempSync('stream_ui_$mode');
      addTearDown(() => dir.deleteSync(recursive: true));
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => dir.path,
      );
      final file = File('${dir.path}/books/b.txt')
        ..createSync(recursive: true)
        ..writeAsStringSync('Hello world.');

      late StreamController<List<int>> controller;
      final state = AppState(
        repo: SettingsRepository(),
        llm: LlmClient(
          httpClient: MockClient.streaming((request, bodyStream) async {
            final body = jsonDecode(
              await utf8.decodeStream(bodyStream),
            ) as Map<String, dynamic>;
            if (body['stream'] != true) {
              return http.StreamedResponse(
                Stream.value(utf8.encode('{"choices":[{"message":{"content":"{}"}}]}')),
                200,
              );
            }
            controller = StreamController<List<int>>();
            return http.StreamedResponse(controller.stream, 200);
          }),
        ),
      );
      final book = Book(
        id: 'ui-$mode',
        title: 'B',
        filePath: file.path,
        format: BookFormat.txt,
        addedAt: DateTime(2026),
      );
      await tester.runAsync(() async {
        await state.loadReaderPrefs();
        await state.setBilingualMode(mode);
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

      await tester.tap(find.byTooltip('Translate this page'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      controller.add(utf8.encode(_sseLine('Bon')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Bon▌'), findsOneWidget);

      controller.add(utf8.encode('${_sseLine('jour.')}data: [DONE]\n'));
      await controller.close();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Bon▌'), findsNothing);
      expect(find.text('Bonjour.'), findsOneWidget);
    });
  }
}
