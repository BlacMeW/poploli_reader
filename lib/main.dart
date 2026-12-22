import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'app.dart';
import 'services/llm_client.dart';
import 'services/settings_repository.dart';
import 'state/app_state.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final repo = SettingsRepository();
  final llm = LlmClient();
  final state = AppState(repo: repo, llm: llm);

  await Future.wait([
    state.loadLibrary(),
    state.loadLlmConfig(),
    state.loadReaderPrefs(),
  ]);

  runApp(
    ChangeNotifierProvider.value(
      value: state,
      child: PoploliApp(state: state),
    ),
  );
}
