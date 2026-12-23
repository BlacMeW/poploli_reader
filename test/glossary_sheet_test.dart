import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:poploli_reader/services/llm_client.dart';
import 'package:poploli_reader/services/settings_repository.dart';
import 'package:poploli_reader/state/app_state.dart';
import 'package:poploli_reader/widgets/glossary_sheet.dart';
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

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('glossary_sheet_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(httpClient: MockClient((_) async => throw StateError('no network in tests'))),
    );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Widget app() => ChangeNotifierProvider.value(
    value: state,
    child: MaterialApp(
      theme: ThemeData(brightness: Brightness.dark),
      // GlossarySheet uses Flexible, so it needs a bounded parent.
      home: Scaffold(body: SizedBox(height: 600, child: GlossarySheet())),
    ),
  );

  /// Opens the add/edit dialog and fills in the form fields by label text.
  Future<void> fillDialog(WidgetTester tester,
      {String? source, String? target, String? note}) async {
    Future<void> type(String labelText, String value) async {
      final field = find.widgetWithText(TextFormField, labelText);
      await tester.enterText(field, value);
    }

    if (source != null) await type('Source term', source);
    if (target != null) await type('Fixed translation', target);
    if (note != null) await type('Note for the model (optional)', note);
  }

  testWidgets('starts empty and explains what the glossary does', (tester) async {
    await tester.pumpWidget(app());

    expect(find.text('Glossary'), findsOneWidget);
    expect(find.text('0 terms'), findsOneWidget);
    expect(find.textContaining('hidden from the model'), findsOneWidget);
    expect(find.byType(ListTile), findsNothing);
  });

  testWidgets('add term saves into the book glossary', (tester) async {
    await tester.pumpWidget(app());

    await tester.tap(find.text('Add term').first);
    await tester.pumpAndSettle();
    expect(find.text('Source term'), findsOneWidget);

    // Save stays disabled until a source term exists.
    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(state.glossary.entries, isEmpty);

    await fillDialog(tester, source: 'Poploli', target: 'ပေါ့ပေါ့လီ', note: 'book title');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(state.glossary.entries.length, 1);
    final e = state.glossary.entries.single;
    expect(e.source, 'Poploli');
    expect(e.target, 'ပေါ့ပေါ့လီ');
    expect(e.note, 'book title');
    expect(e.wholeWord, isTrue); // default stays on

    // The list now shows the entry and the badge counts it.
    expect(find.text('1 terms'), findsOneWidget);
    expect(find.text('Poploli'), findsOneWidget);
  });

  testWidgets('invalid regex blocks saving', (tester) async {
    await tester.pumpWidget(app());

    await tester.tap(find.text('Add term').first);
    await tester.pumpAndSettle();

    await fillDialog(tester, source: 'a(b');
    // Turn on the regex switch first, then (re)type so validation re-runs.
    await tester.tap(find.text('Regular expression'));
    await tester.pumpAndSettle();
    await fillDialog(tester, source: 'a(b');
    await tester.pumpAndSettle();
    expect(find.text('Invalid regex pattern'), findsOneWidget);

    // Save stays disabled while the pattern is invalid.
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(state.glossary.entries, isEmpty);
  });

  testWidgets('tapping an entry edits it in place', (tester) async {
    state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(httpClient: MockClient((_) async => throw StateError('no network in tests'))),
    );
    await tester.pumpWidget(app());

    // Seed one entry through the dialog so defaults are realistic.
    await tester.tap(find.text('Add term').first);
    await tester.pumpAndSettle();
    await fillDialog(tester, source: 'Lolipop', target: 'လိုးလီပေါ့');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Lolipop'));
    await tester.pumpAndSettle();
    expect(find.text('Edit term'), findsOneWidget);

    // The form is prefilled.
    final sourceField = tester.widget<TextFormField>(
      find.widgetWithText(TextFormField, 'Source term'),
    );
    expect(sourceField.controller?.text, 'Lolipop');

    await tester.enterText(
        find.widgetWithText(TextFormField, 'Fixed translation'), 'အသစ်ပြန်နျ');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(state.glossary.entries.length, 1);
    expect(state.glossary.entries.single.target, 'အသစ်ပြန်နျ');
  });

  testWidgets('delete removes the entry again', (tester) async {
    await tester.pumpWidget(app());

    await tester.tap(find.text('Add term').first);
    await tester.pumpAndSettle();
    await fillDialog(tester, source: 'Poploli', target: 'ပေါ့ပေါ့လီ');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(state.glossary.entries.length, 1);

    await tester.tap(find.byTooltip('Delete term'));
    await tester.pumpAndSettle();

    expect(state.glossary.entries, isEmpty);
    expect(find.text('0 terms'), findsOneWidget);
  });

  testWidgets('cancel leaves the glossary untouched', (tester) async {
    await tester.pumpWidget(app());

    await tester.tap(find.text('Add term').first);
    await tester.pumpAndSettle();
    await fillDialog(tester, source: 'Poploli', target: 'ပေါ့ပေါ့လီ');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(state.glossary.entries, isEmpty);
  });
}
