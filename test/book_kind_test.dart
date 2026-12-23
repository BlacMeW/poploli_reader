import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/screens/library_screen.dart';
import 'package:poploli_reader/services/llm_client.dart';
import 'package:poploli_reader/services/settings_repository.dart';
import 'package:poploli_reader/services/style_rules.dart';
import 'package:poploli_reader/state/app_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('book_kind_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      ),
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

  /// A book backed by a real file under the app-support books dir, so
  /// [AppState.openBook] can actually parse it.
  Future<Book> mkBook() async {
    final id = 'kind-${bookNumber++}';
    final file = File('${dir.path}/books/$id.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('Hello world.\n\nSecond paragraph here.');
    return Book(
      id: id,
      title: 'Book $id',
      filePath: file.path,
      format: BookFormat.txt,
      addedAt: DateTime(2026),
    );
  }

  testWidgets('setBookKindFor persists the kind for a closed book only', (
    tester,
  ) async {
    final a = await mkBook();
    final b = await mkBook();
    await tester.runAsync(() async {
      await state.loadReaderPrefs();
      await state.setBookKindFor(a, BookKind.nonFiction);
    });
    await tester.runAsync(() async {
      expect(await state.repo.loadBookKind(a.id), BookKind.nonFiction);
      expect(await state.bookKindOf(a.id), BookKind.nonFiction);
      // Untouched books keep the default without writing to the repo.
      expect(await state.bookKindOf(b.id), BookKind.fiction);
      expect(await state.repo.loadBookKind(b.id), BookKind.fiction);
    });
  });

  testWidgets('setBookKindFor on the open book updates the live kind', (
    tester,
  ) async {
    final book = await mkBook();
    await tester.runAsync(() async {
      await state.loadReaderPrefs();
      await state.openBook(book);
      await state.setBookKindFor(book, BookKind.nonFiction);
    });
    expect(state.bookKind, BookKind.nonFiction);
    await tester.runAsync(() async {
      expect(await state.repo.loadBookKind(book.id), BookKind.nonFiction);
    });
  });

  testWidgets('library tiles show the per-book ရသ/သုတ badge', (tester) async {
    final a = await mkBook();
    final b = await mkBook();
    await tester.runAsync(() async {
      await state.loadReaderPrefs();
      await state.repo.saveBooks([a, b]);
      await state.repo.saveBookKind(b.id, BookKind.nonFiction);
      await state.loadLibrary();
    });
    await tester.pumpWidget(app(const LibraryScreen()));
    await tester.pumpAndSettle();
    expect(find.text('ရသ'), findsOneWidget);
    expect(find.text('သုတ'), findsOneWidget);
  });

  testWidgets('tapping the badge opens the book-type picker', (tester) async {
    final book = await mkBook();
    await tester.runAsync(() async {
      await state.loadReaderPrefs();
      await state.repo.saveBooks([book]);
      await state.loadLibrary();
    });
    await tester.pumpWidget(app(const LibraryScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ရသ'));
    await tester.pumpAndSettle();
    expect(find.text('Book type'), findsOneWidget);
    expect(find.byType(RadioListTile<BookKind>), findsNWidgets(2));
  });
}
