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

/// Auto-advance flow: with auto-translate on, finishing a page's translation
/// turns to the next page automatically, keeps going across chapters, stops at
/// the end of the book, and a manual page turn takes over immediately.
void main() {
  late Directory support;
  var bookNumber = 0;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    support = Directory.systemTemp.createTempSync('reader_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => support.path,
    );
  });

  tearDown(() {
    if (support.existsSync()) {
      support.deleteSync(recursive: true);
    }
  });

  Book makeBook() {
    String chapter(String name) => [
      'Chapter $name',
      for (var i = 0; i < 30; i++) '$name paragraph $i is here.',
    ].join('\n\n');
    final file = File('${support.path}/books/b${bookNumber++}.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('${chapter('One')}\n\n${chapter('Two')}\n');
    return Book(
      id: 'auto-$bookNumber',
      title: 'Auto book',
      filePath: file.path,
      format: BookFormat.txt,
      addedAt: DateTime(2026),
    );
  }

  LlmClient fakeLlm() {
    return LlmClient(
      httpClient: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final messages = body['messages'] as List;
        final user = messages.firstWhere((m) => m['role'] == 'user');
        final content = user['content'] as String;
        final match =
            RegExp(r'<p id="p-\d+">([^<]*)</p>').firstMatch(content);
        final text = match?.group(1) ?? '';
        final chunk = jsonEncode({
          'choices': [
            {
              'delta': {'content': 'translated: ${text.trim()}'},
            },
          ],
        });
        return http.Response(
          'data: $chunk\n\ndata: [DONE]\n',
          200,
          headers: {'content-type': 'text/event-stream; charset=utf-8'},
        );
      }),
    );
  }

  /// Drives the auto-translate → 2s advance cycle past the 400ms debounce
  /// without tripping the settle-timeout. Exactly one advance window per
  /// call: calling it once per expected page turn, because each cycle also
  /// schedules the *next* advance 2s after the new page's translation.
  Future<void> settleFlow(WidgetTester tester) async {
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
  }

  ({int chapter, int page, bool lastInChapter}) position(WidgetTester tester) {
    final text =
        tester.widget<Text>(find.textContaining('· p ')).data!;
    final m = RegExp(r'^(\d+) / 2 · p (\d+)/(\d+)$').firstMatch(text);
    expect(m, isNotNull, reason: 'unexpected position text: $text');
    return (
      chapter: int.parse(m!.group(1)!),
      page: int.parse(m.group(2)!),
      lastInChapter: m.group(2) == m.group(3),
    );
  }

  Finder button(String label) => find.ancestor(
        of: find.text(label),
        matching: find.byWidgetPredicate((w) => w is TextButton),
      );

  Future<AppState> openBookWithAutoTranslate(
    WidgetTester tester,
    Book book, {
    bool autoTranslate = true,
    bool configureLlm = true,
  }) async {
    final state = AppState(repo: SettingsRepository(), llm: fakeLlm());
    await tester.runAsync(() async {
      await state.loadReaderPrefs();
      if (configureLlm) {
        await state.saveLlmConfig(const LlmConfig(
          baseUrl: 'http://localhost:8000/v1',
          apiKey: '',
          model: 'm',
          targetLanguageName: 'Myanmar',
        ));
      }
      if (autoTranslate) {
        await state.setAutoTranslate(true);
      }
      await state.openBook(book);
    });
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(home: ReaderScreen(book: book)),
      ),
    );
    await tester.pumpAndSettle();
    return state;
  }

  testWidgets('auto-translate turns pages forward until the book ends',
      (tester) async {
    final state = await openBookWithAutoTranslate(tester, makeBook());

    // Page 1 gets translated and advances without any tap. One settle =
    // 400ms debounce + translate + the 2s advance, landing on page 2 with
    // page 2's own advance still pending.
    for (var i = 0; i < 2; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pump(const Duration(milliseconds: 600));
    expect(position(tester).page, 2);
    expect(position(tester).chapter, 1);
    expect(state.chapterTranslations, isNotEmpty);

    // Keeps walking through the chapter.
    await settleFlow(tester);
    expect(position(tester).page, 3);

    // Walk all the way to the end; the last settle at the very end of the
    // book must leave us parked on the final page, not looping forever.
    var guard = 0;
    while (true) {
      final pos = position(tester);
      if (pos.chapter == 2 && pos.lastInChapter) {
        break;
      }
      await settleFlow(tester);
      expect(++guard, lessThan(60), reason: 'auto-advance never reached the end');
    }
    final settled = position(tester);
    expect(settled.chapter, 2);
    expect(settled.lastInChapter, isTrue);

    // One more settle at the end: nothing new should happen (no crash,
    // no phantom pages).
    await settleFlow(tester);
    expect(position(tester).chapter, 2);
    expect(position(tester).lastInChapter, isTrue);
  });

  testWidgets('auto-advance crosses into the next chapter', (tester) async {
    await openBookWithAutoTranslate(tester, makeBook());

    // Run the auto-translate flow page by page and verify the chapter
    // transition once the reader crosses into chapter 2.
    var guard = 0;
    while (position(tester).chapter == 1) {
      await settleFlow(tester);
      expect(++guard, lessThan(40));
    }
    final pos = position(tester);
    expect(pos.chapter, 2);
    expect(pos.page, greaterThanOrEqualTo(1));
  });

  testWidgets('manual page turn cancels the pending auto-advance',
      (tester) async {
    await openBookWithAutoTranslate(tester, makeBook());

    // Let the 400ms debounce fire the translation, but not the 2s advance.
    await tester.pump(const Duration(milliseconds: 600));
    // Translation completed; the 2s timer is now pending. Turn pages by hand.
    await tester.tap(button('Next'));

    // The manual turn cancels the pending auto-advance, and the manual turn
    // itself schedules a fresh translate + 2s cycle for page 2. One advance
    // cycle takes ~2.4s (400ms debounce + translation + 2s), so pump just
    // past it: page 2 reached, the next advance not yet fired.
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));
    final pos = position(tester);
    expect(pos.chapter, 1);
    expect(pos.page, 2);
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('no auto-advance when auto-translate is off', (tester) async {
    final state = await openBookWithAutoTranslate(
      tester,
      makeBook(),
      autoTranslate: false,
    );

    await settleFlow(tester);
    expect(position(tester).page, 1);
    expect(state.chapterTranslations, isEmpty);
  });
}
