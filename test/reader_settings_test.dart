import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/screens/reader_screen.dart';
import 'package:poploli_reader/screens/settings_screen.dart';
import 'package:poploli_reader/services/llm_client.dart';
import 'package:poploli_reader/services/settings_repository.dart';
import 'package:poploli_reader/services/style_rules.dart';
import 'package:poploli_reader/state/app_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// WCAG contrast ratio; [text] may be translucent.
double contrast(Color text, Color background) {
  final a = Color.alphaBlend(text, background).computeLuminance();
  final b = background.computeLuminance();
  return (max(a, b) + 0.05) / (min(a, b) + 0.05);
}

/// The test font draws every letter as a wide square; layouts need a real one.
Future<void> loadRoboto() async {
  final fonts =
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts';
  final loader = FontLoader('Roboto');
  for (final weight in ['Regular', 'Medium', 'Bold']) {
    final bytes = File('$fonts/Roboto-$weight.ttf').readAsBytesSync();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}

void main() {
  setUpAll(loadRoboto);

  late Directory dir;
  late AppState state;
  var bookNumber = 0;
  final prompts = <String>[]; // system prompts sent

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('settings_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Widget app(Widget home) => ChangeNotifierProvider.value(
    value: state,
    child: MaterialApp(
      theme: ThemeData(
        brightness: Brightness.dark,
        appBarTheme: const AppBarTheme(
          titleTextStyle: TextStyle(fontSize: 20, color: Colors.white),
        ),
      ),
      home: home,
    ),
  );

  /// Opens a book and translates its first page.
  Future<void> open(WidgetTester tester) async {
    state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(
        httpClient: MockClient((request) async {
          final messages =
              ((jsonDecode(request.body) as Map)['messages'] as List);
            final content =
                messages.firstWhere((m) => m['role'] == 'user')['content']
                    as String;
            // The style rules travel in the system message; record both so
            // style assertions can check the full request.
            final system =
                messages.firstWhere((m) => m['role'] == 'system')['content']
                    as String;
            prompts.add('$system\n$content');
            // The prompt embeds a consistency-context block that may quote
            // digits from earlier paragraphs; only parse the actual
            // paragraph text inside the <p id="..."> tag.
            final para =
                RegExp(r'<p id="p-\d+">([^<]*)</p>')
                    .firstMatch(content)
                    ?.group(1) ??
                '';
            final m = RegExp(r'Paragraph number (\d+)').firstMatch(para);
            final String translation;
            if (para.contains('It goes on and on')) {
              // Sentence-by-sentence translation sends each sentence
              // separately; the second reply must not repeat the paragraph
              // number or the joined output fails number validation.
              translation = 'Cela continue encore et encore.';
            } else if (m != null) {
              translation = 'Le paragraphe numéro ${m.group(1)} est ici.';
            } else {
              translation = 'Une phrase traduite.';
            }
            // The client POSTs stream: true and serves streamed SSE deltas
            // verbatim as the single-sentence translation, so the mock serves
            // plain-text SSE deltas — no batch JSON wrapper. The number keeps
            // the paragraph's own digit so number validation stays happy.
            return http.Response(
              'data: '
              '${jsonEncode({'choices': [{'delta': {'content': translation}}]})}\n\n'
              'data: [DONE]\n',
              200,
              headers: {'content-type': 'text/event-stream; charset=utf-8'},
            );
        }),
      ),
    );
    final file = File('${dir.path}/books/b.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        [
          for (var i = 0; i < 20; i++)
            'Paragraph number $i is here. It goes on and on.',
        ].join('\n\n'),
      );
    final book = Book(
      id: 'settings-${bookNumber++}',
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
    await tester.pumpWidget(app(ReaderScreen(book: book)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Translate this page'));
    await tester.pumpAndSettle(const Duration(milliseconds: 50));
    // Let "Page translated" go away.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(state.chapterTranslations, isNotEmpty);
  }

  /// Every text on screen, with the colour it is painted in.
  void expectReadable(WidgetTester tester, Finder within, Color background) {
    var checked = 0;
    void check(InlineSpan? span, Color? inherited) {
      if (span is! TextSpan) return;
      final color = span.style?.color ?? inherited;
      final text = span.text ?? '';
      if (text.trim().isNotEmpty) {
        checked++;
        expect(color, isNotNull, reason: text);
        expect(
          contrast(color!, background),
          greaterThanOrEqualTo(4.5),
          reason: '"$text" is $color on $background',
        );
      }
      for (final c in span.children ?? const <InlineSpan>[]) {
        check(c, color);
      }
    }

    for (final e
        in find
            .descendant(of: within, matching: find.byType(RichText))
            .evaluate()) {
      final text = (e.widget as RichText).text;
      // Icons are glyphs of an icon font.
      if (text.style?.fontFamily?.contains('Icons') ?? false) continue;
      // A disabled button is meant to look faded.
      final button = e.findAncestorWidgetOfExactType<TextButton>();
      if (button != null && !button.enabled) continue;
      check(text, null);
    }
    for (final e
        in find
            .descendant(of: within, matching: find.byType(EditableText))
            .evaluate()) {
      final editable = e.widget as EditableText;
      check(
        TextSpan(text: editable.controller.text, style: editable.style),
        null,
      );
    }
    expect(checked, greaterThan(3));
  }

  for (final mode in ['light', 'dark', 'sepia']) {
    for (final view in ['interleaved', 'sideBySide', 'off']) {
      testWidgets('$mode theme is readable in $view view', (tester) async {
        await open(tester);
        await state.setReadTheme(mode);
        await state.setBilingualMode(view);
        await tester.pumpAndSettle();
        final page = find.byType(Scaffold);
        final background = Theme.of(tester.element(find.byType(AppBar)))
            .scaffoldBackgroundColor;
        expect(background.computeLuminance() > 0.5, mode != 'dark');
        expectReadable(tester, page, background);
      });
    }

    testWidgets('$mode theme is readable in the settings sheet', (
      tester,
    ) async {
      await open(tester);
      await tester.tap(find.byTooltip('Reader settings'));
      await tester.pumpAndSettle();
      // Chosen in the open sheet, which has to follow.
      await tester.tap(
        find.text('${mode[0].toUpperCase()}${mode.substring(1)}'),
      );
      await tester.pumpAndSettle();
      expect(state.readTheme, mode);
      final sheet = find.byType(BottomSheet);
      final theme = Theme.of(tester.element(find.text('Reading')));
      expectReadable(
        tester,
        sheet,
        theme.bottomSheetTheme.backgroundColor ?? theme.colorScheme.surface,
      );
    });
  }

  testWidgets('the settings sheet fits a small phone', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    await open(tester);
    await tester.tap(find.byTooltip('Reader settings'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Show flagged paragraphs only'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('flagged only, without flags, offers the way back', (
    tester,
  ) async {
    await open(tester);
    state.setFlaggedOnly(true);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Show all paragraphs'));
    await tester.pumpAndSettle();
    expect(find.text('Paragraph number 0 is here.'), findsOneWidget);
  });

  testWidgets('font, size, spacing and margins change the page', (
    tester,
  ) async {
    await open(tester);
    TextStyle style() =>
        tester.widget<SelectableText>(find.byType(SelectableText).first).style!;
    final serif = style().fontFamily;
    await state.setFontFamily('sans');
    await state.setFontSize(26);
    await state.setLineHeight(2);
    await state.setMargins(48);
    await tester.pumpAndSettle();
    expect(style().fontFamily, isNot(serif));
    expect(style().fontSize, 26);
    expect(style().height, 2);
    expect(
      tester
          .widget<SingleChildScrollView>(
            find.byType(SingleChildScrollView).first,
          )
          .padding!
          .resolve(TextDirection.ltr)
          .left,
      48,
    );
  });

  testWidgets('changing the language swaps the open chapter', (tester) async {
    await open(tester);
    final french = state.chapterTranslations.length;
    await state.saveLlmConfig(
      state.llmConfig.copyWith(targetLanguageName: 'Myanmar'),
    );
    expect(state.chapterTranslations, isEmpty);
    await state.saveLlmConfig(
      state.llmConfig.copyWith(targetLanguageName: 'French'),
    );
    expect(state.chapterTranslations, hasLength(french));
  });

  testWidgets('an empty custom language keeps the one in use', (tester) async {
    tester.view.physicalSize = const Size(2400, 6000);
    addTearDown(tester.view.reset);
    state = AppState(repo: SettingsRepository(), llm: LlmClient());
    await state.saveLlmConfig(
      state.llmConfig.copyWith(targetLanguageName: 'Shan'),
    );
    await tester.pumpWidget(app(const SettingsScreen()));
    await tester.pumpAndSettle();
    expect(find.text('Other…'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Shan'), '');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(state.llmConfig.targetLanguageName, 'Shan');
  });

  testWidgets('book type and options have their own translations', (
    tester,
  ) async {
    await open(tester);
    await state.saveLlmConfig(
      state.llmConfig.copyWith(targetLanguageName: 'Myanmar'),
    );
    await state.setAutoTranslate(true);
    await tester.tap(find.byTooltip('Reader settings'));
    await tester.pumpAndSettle();
    Future<void> tap(String label) async {
      await tester.ensureVisible(find.text(label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      // Past the auto-translate wait: the page is translated again.
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
    }

    prompts.clear();
    await tap('သုတ');
    expect(state.bookKind, BookKind.nonFiction);
    expect(prompts, isNotEmpty);
    expect(prompts.every((p) => p.contains('NON-FICTION STYLE (သုတ)')), isTrue);

    prompts.clear();
    await tap('သုတ options');
    await tap('Myanmar digits (၁၂၃)');
    expect(state.translationStyle.sutaDigits, 'target');
    expect(prompts.first, contains('write numbers in Myanmar digits'));

    // The page was already translated as ရသ before.
    await tap('ရသ');
    prompts.clear();
    await tap('Rich');
    expect(prompts.last, contains('LITERARY STYLE (ရသ)'));
    expect(prompts.last, contains('evocative literary words'));

    // Back to a style already used: its translations return, no requests.
    prompts.clear();
    await tap('Crisp');
    expect(prompts, isEmpty);
    expect(state.chapterTranslations, isNotEmpty);

    // Saved: the type with the book, the options for all books.
    await state.setBookKind(BookKind.nonFiction);
    final repo = SettingsRepository();
    expect(await repo.loadBookKind(state.currentBook!.id), BookKind.nonFiction);
    expect(await repo.loadBookKind('another'), BookKind.fiction);
    expect((await repo.loadTranslationStyle()).sutaDigits, 'target');
  });

  testWidgets('two pages: text on both sides, all of it once', (tester) async {
    await open(tester);
    await state.setPageView('double');
    await tester.pumpAndSettle();
    final middle = tester.getCenter(find.byType(Scaffold)).dx;
    final shown = StringBuffer();
    for (var turn = 0; ; turn++) {
      final sides = [0, 0];
      final found = <(int, double, String)>[];
      for (final e in find.byType(SelectableText).evaluate()) {
        final text = (e.widget as SelectableText).data!;
        if (text == 'Une phrase traduite.') continue;
        if (RegExp(r'^Le paragraphe num\u00e9ro \d+ est ici\.$')
            .hasMatch(text)) {
          continue;
        }
        if (text == 'Cela continue encore et encore.') continue;
        final at = tester.getTopLeft(find.byWidget(e.widget));
        final side = at.dx < middle ? 0 : 1;
        sides[side]++;
        found.add((side, at.dy, text));
      }
      expect(sides[0], greaterThan(0), reason: 'left of spread $turn');
      expect(sides[1], greaterThan(0), reason: 'right of spread $turn');
      found.sort((a, b) => a.$1 != b.$1 ? a.$1 - b.$1 : a.$2.compareTo(b.$2));
      shown.writeAll([for (final f in found) '${f.$3} ']);
      final next = find.ancestor(
        of: find.text('Next'),
        matching: find.byWidgetPredicate((w) => w is TextButton),
      );
      if (!tester.widget<TextButton>(next).enabled) break;
      await tester.tap(next);
      await tester.pumpAndSettle();
    }
    expect(
      shown.toString().trim(),
      state.parsedBook!.chapters.first.paragraphs.join(' '),
    );
  });

  for (final view in ['interleaved', 'sideBySide', 'off']) {
    testWidgets('two pages fit the window in $view view', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1150, 680);
      addTearDown(tester.view.reset);
      await open(tester);
      await state.setBilingualMode(view);
      await state.setPageView('double');
      await tester.pumpAndSettle();
      double overflow() => tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(SingleChildScrollView),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position
          .maxScrollExtent;

      // A full untranslated spread, before and after its translation arrives.
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.text('Next'));
        await tester.pumpAndSettle();
        if (find.textContaining('Paragraph number').evaluate().length > 3) {
          break;
        }
      }
      final texts = find.textContaining('Paragraph number').evaluate().length;
      expect(texts, greaterThan(3));
      expect(overflow(), 0);
      await tester.tap(find.byTooltip('Translate this page'));
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      expect(overflow(), 0);
    });
  }

  for (final size in [const Size(420, 640), const Size(800, 500)]) {
    testWidgets('single page fits the window without vertical scroll ($size)', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await open(tester);
      await state.setPageView('single');
      await tester.pumpAndSettle();

      double singleOverflow() => tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(SingleChildScrollView),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position
          .maxScrollExtent;

      expect(singleOverflow(), 0);
      await tester.tap(find.text('Next'));
      await tester.pumpAndSettle();
      expect(singleOverflow(), 0);
    });
  }

  testWidgets(
    'resizing the window reflows single page without vertical scroll',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 800);
      addTearDown(tester.view.reset);
      await open(tester);
      await state.setPageView('single');
      await tester.pumpAndSettle();

      final initialLabel = tester
          .widget<Text>(find.textContaining('· p '))
          .data!;
      final initialTotal = int.parse(
        RegExp(r'p \d+/(\d+)$').firstMatch(initialLabel)!.group(1)!,
      );

      // Shrink the window height: more pages, still zero vertical scroll.
      tester.view.physicalSize = const Size(500, 420);
      await tester.pumpAndSettle();

      final resizedLabel = tester
          .widget<Text>(find.textContaining('· p '))
          .data!;
      final resizedTotal = int.parse(
        RegExp(r'p \d+/(\d+)$').firstMatch(resizedLabel)!.group(1)!,
      );
      expect(resizedTotal, greaterThan(initialTotal));

      final maxScroll = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(SingleChildScrollView),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position
          .maxScrollExtent;
      expect(maxScroll, 0);
    },
  );

  testWidgets('changing the layout keeps the place in the chapter', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    final onPageTwo = RegExp(r'Paragraph number \d+')
        .firstMatch(
          tester
              .widget<SelectableText>(find.byType(SelectableText).first)
              .data!,
        )!
        .group(0)!;
    await state.setPageView('double');
    await tester.pumpAndSettle();
    expect(find.textContaining(onPageTwo), findsWidgets);
    await state.setPageView('single');
    await tester.pumpAndSettle();
    expect(state.pageView, 'single');
  });

  testWidgets('translations are saved only when wanted', (tester) async {
    await open(tester);
    Future<int> saved() async =>
        (await SettingsRepository().loadCachedTranslations(
          state.currentBook!.id,
          state.parsedBook!.chapters.first.id,
          state.llmConfig,
        ))?.length ??
        0;
    final onPage = state.chapterTranslations.length;
    expect(await saved(), onPage);

    await state.setSaveTranslations(false);
    await state.translateParagraph('p-19', 'Paragraph number 19 is here.');
    expect(state.chapterTranslations, hasLength(onPage + 1));
    expect(await saved(), onPage);
    // Clearing one does not save the unsaved one.
    await state.clearTranslations(['p-0']);
    expect(state.chapterTranslations, hasLength(onPage));
    expect(await saved(), onPage - 1);

    await state.setSaveTranslations(true);
    expect(await saved(), onPage);
  });

  testWidgets('clear translations from the sheet', (tester) async {
    await open(tester);
    Future<void> clear(String scope) async {
      await tester.tap(find.byTooltip('Reader settings'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Clear translations…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear translations…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(scope));
      await tester.pumpAndSettle();
    }

    await state.translateParagraph('p-19', 'Paragraph number 19 is here.');
    await clear('Cancel');
    expect(state.chapterTranslations.length, greaterThan(1));
    await clear('This page');
    expect(state.chapterTranslations.containsKey('p-0'), isFalse);
    expect(state.chapterTranslations.containsKey('p-19'), isTrue);
    await clear('Whole book');
    expect(state.chapterTranslations, isEmpty);
    await state.loadChapterTranslations(state.parsedBook!, 0);
    expect(state.chapterTranslations, isEmpty);
  });
}
