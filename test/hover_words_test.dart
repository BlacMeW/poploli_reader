import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/services/llm_client.dart';
import 'package:poploli_reader/services/settings_repository.dart';
import 'package:poploli_reader/state/app_state.dart';
import 'package:poploli_reader/widgets/hover_words.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('resting the mouse on a word shows its meaning, asked once', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final asked = <String>[];
    final state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(
        httpClient: MockClient((request) async {
          final messages =
              (jsonDecode(request.body) as Map)['messages'] as List;
          asked.add(messages.last['content'] as String);
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'content': 'a greeting'},
                },
              ],
            }),
            200,
          );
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
    const text = 'Hello world.';
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const MaterialApp(
          home: Scaffold(
            body: HoverWords(text: text, child: SelectableText(text)),
          ),
        ),
      ),
    );

    final start = tester.getTopLeft(find.byType(SelectableText));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(700, 500));
    Future<void> rest(Offset at) async {
      await mouse.moveTo(at);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
    }

    await rest(start + const Offset(10, 8));
    expect(find.text('Hello'), findsOneWidget);
    expect(find.text('a greeting'), findsOneWidget);
    expect(asked.single, contains('Word: Hello'));

    // Off the text: the popup goes.
    await rest(const Offset(700, 500));
    expect(find.text('a greeting'), findsNothing);

    await rest(start + const Offset(10, 8));
    expect(find.text('a greeting'), findsOneWidget);
    expect(asked, hasLength(1));
    await mouse.removePointer();
  });
}
