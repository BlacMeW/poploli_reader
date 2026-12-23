import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/screens/reader_screen.dart';
import 'package:poploli_reader/services/llm_client.dart';
import 'package:poploli_reader/services/settings_repository.dart';
import 'package:poploli_reader/state/app_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory support;
  late AppState state;
  var bookNumber = 0; // the reader remembers positions per book id

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    support = Directory.systemTemp.createTempSync('reader_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => support.path,
        );
  });
  tearDown(() => support.deleteSync(recursive: true));

  /// Opens a two-chapter book of 30 paragraphs each.
  Future<void> open(WidgetTester tester) async {
    String chapter(String name) => [
      'Chapter $name',
      for (var i = 0; i < 30; i++) '$name paragraph $i is here.',
    ].join('\n\n');
    final file = File('${support.path}/books/b.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('${chapter('One')}\n\n${chapter('Two')}\n');
    state = AppState(repo: SettingsRepository(), llm: LlmClient());
    final book = Book(
      id: 'turn-${bookNumber++}',
      title: 'B',
      filePath: file.path,
      format: BookFormat.txt,
      addedAt: DateTime(2026),
    );
    await tester.runAsync(() => state.openBook(book));
    expect(state.parseError, isNull);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(home: ReaderScreen(book: book)),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// The "p 2/8" part of the bottom label, with the chapter: (1, 2, 8).
  (int, int, int) position(WidgetTester tester) {
    final label = tester.widget<Text>(find.textContaining('· p ')).data!;
    final n = RegExp(
      r'^(\d+) / 2 · p (\d+)/(\d+)$',
    ).firstMatch(label)!.groups([1, 2, 3]).map((g) => int.parse(g!)).toList();
    return (n[0], n[1], n[2]);
  }

  Finder button(String label) => find.ancestor(
    of: find.text(label),
    matching: find.byWidgetPredicate((w) => w is TextButton),
  );

  testWidgets('the buttons turn pages and cross chapters', (tester) async {
    await open(tester);
    final last = position(tester).$3;
    expect(last, greaterThan(2));
    expect(tester.widget<TextButton>(button('Previous')).enabled, isFalse);

    await tester.tap(button('Next'));
    await tester.pumpAndSettle();
    expect(position(tester), (1, 2, last));

    for (var i = 2; i <= last; i++) {
      await tester.tap(button('Next'));
      await tester.pumpAndSettle();
    }
    expect(position(tester), (2, 1, last));

    // Back over the boundary: the page just before, not the chapter's start.
    await tester.tap(button('Previous'));
    await tester.pumpAndSettle();
    expect(position(tester), (1, last, last));

    for (var i = 0; i < last; i++) {
      await tester.tap(button('Next'));
      await tester.pumpAndSettle();
    }
    expect(position(tester), (2, last, last));
    expect(tester.widget<TextButton>(button('Next')).enabled, isFalse);
  });

  testWidgets('swiping over the text turns the page', (tester) async {
    await open(tester);
    final last = position(tester).$3;
    final text = find.byType(SelectableText).at(1);

    await tester.fling(text, const Offset(-200, 10), 1500);
    await tester.pumpAndSettle();
    expect(position(tester), (1, 2, last));

    await tester.fling(text, const Offset(200, 10), 1500);
    await tester.pumpAndSettle();
    expect(position(tester), (1, 1, last));

    // At the start of the book there is nothing to go back to.
    await tester.fling(text, const Offset(200, 10), 1500);
    await tester.pumpAndSettle();
    expect(position(tester), (1, 1, last));
  }, variant: TargetPlatformVariant.all());

  testWidgets('a two-finger trackpad swipe turns the page', (tester) async {
    await open(tester);
    await tester.trackpadFling(
      find.byType(SelectableText).at(1),
      const Offset(-200, 0),
      1500,
    );
    await tester.pumpAndSettle();
    expect(position(tester).$2, 2);
  });

  testWidgets('scrolling, slow drags and mouse drags do not', (tester) async {
    await open(tester);
    final text = find.byType(SelectableText).at(1);
    await tester.fling(text, const Offset(-80, -200), 1500);
    await tester.pumpAndSettle();
    await tester.timedDrag(
      find.byType(SelectableText).at(1),
      const Offset(-200, 0),
      const Duration(seconds: 1),
    );
    await tester.pumpAndSettle();
    await tester.fling(
      find.byType(SelectableText).at(1),
      const Offset(-200, 0),
      1500,
      deviceKind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(position(tester).$2, 1);
  });
}
