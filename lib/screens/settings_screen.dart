import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/models.dart';
import '../state/app_state.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _baseUrlCtrl;
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _modelCtrl;
  late final TextEditingController _customLangCtrl;

  late String _targetLanguage;
  bool _customLanguage = false;
  bool _saving = false;

  static const _languages = <String>[
    'Vietnamese',
    'Japanese',
    'Korean',
    'Chinese',
    'French',
    'German',
    'Spanish',
    'Russian',
  ];

  static const _presets = <_ProviderPreset>[
    _ProviderPreset(
      name: 'OpenAI',
      baseUrl: 'https://api.openai.com/v1',
      model: 'gpt-4o-mini',
      keyHint: 'sk-...',
    ),
    _ProviderPreset(
      name: 'Groq',
      baseUrl: 'https://api.groq.com/openai/v1',
      model: 'llama-3.3-70b-versatile',
      keyHint: 'gsk_...',
    ),
    _ProviderPreset(
      name: 'OpenRouter',
      baseUrl: 'https://openrouter.ai/api/v1',
      model: 'openai/gpt-4o-mini',
      keyHint: 'sk-or-...',
    ),
    _ProviderPreset(
      name: 'Ollama',
      baseUrl: 'http://localhost:11434/v1',
      model: 'llama3.1',
      keyHint: 'ollama',
    ),
  ];

  @override
  void initState() {
    super.initState();
    final config = context.read<AppState>().llmConfig;
    _baseUrlCtrl = TextEditingController(text: config.baseUrl);
    _apiKeyCtrl = TextEditingController(text: config.apiKey);
    _modelCtrl = TextEditingController(text: config.model);
    _customLangCtrl = TextEditingController();
    if (_languages.contains(config.targetLanguageName)) {
      _targetLanguage = config.targetLanguageName;
    } else {
      _targetLanguage = _languages.first;
      _customLanguage = true;
      _customLangCtrl.text = config.targetLanguageName;
    }
  }

  @override
  void dispose() {
    _baseUrlCtrl.dispose();
    _apiKeyCtrl.dispose();
    _modelCtrl.dispose();
    _customLangCtrl.dispose();
    super.dispose();
  }

  void _applyPreset(_ProviderPreset preset) {
    setState(() {
      _baseUrlCtrl.text = preset.baseUrl;
      _modelCtrl.text = preset.model;
      if (_apiKeyCtrl.text.isEmpty) {
        _apiKeyCtrl.text = preset.keyHint == 'ollama' ? 'ollama' : '';
      }
    });
  }

  Future<void> _save() async {
    final state = context.read<AppState>();
    final language =
        _customLanguage && _customLangCtrl.text.trim().isNotEmpty
            ? _customLangCtrl.text.trim()
            : _targetLanguage;
    setState(() => _saving = true);
    await state.saveLlmConfig(
      state.llmConfig.copyWith(
        baseUrl: _baseUrlCtrl.text.trim(),
        apiKey: _apiKeyCtrl.text.trim(),
        model: _modelCtrl.text.trim(),
        targetLanguageName: language,
      ),
    );
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Settings saved')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        actions: [
          TextButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? 'Saving…' : 'Save'),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _SectionHeader(
            icon: Icons.smart_toy_outlined,
            title: 'AI translation',
            subtitle: state.aiConfigured
                ? 'Configured — ${state.llmConfig.model}'
                : 'Not configured yet',
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (final preset in _presets)
                ActionChip(
                  label: Text(preset.name),
                  onPressed: () => _applyPreset(preset),
                ),
            ],
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _baseUrlCtrl,
            decoration: const InputDecoration(
              labelText: 'Base URL',
              hintText: 'https://api.openai.com/v1',
              border: OutlineInputBorder(),
            ),
            keyboardType: TextInputType.url,
            autocorrect: false,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _apiKeyCtrl,
            decoration: const InputDecoration(
              labelText: 'API key',
              border: OutlineInputBorder(),
            ),
            obscureText: true,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _modelCtrl,
            decoration: const InputDecoration(
              labelText: 'Model',
              hintText: 'gpt-4o-mini',
              border: OutlineInputBorder(),
            ),
            autocorrect: false,
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            initialValue: _customLanguage ? null : _targetLanguage,
            decoration: const InputDecoration(
              labelText: 'Target language',
              border: OutlineInputBorder(),
            ),
            items: [
              for (final lang in _languages)
                DropdownMenuItem(value: lang, child: Text(lang)),
              const DropdownMenuItem(value: '__custom__', child: Text('Other…')),
            ],
            onChanged: (value) {
              setState(() {
                if (value == '__custom__') {
                  _customLanguage = true;
                } else if (value != null) {
                  _customLanguage = false;
                  _targetLanguage = value;
                }
              });
            },
          ),
          if (_customLanguage) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _customLangCtrl,
              decoration: const InputDecoration(
                labelText: 'Language name (English)',
                hintText: 'e.g. Italian',
                border: OutlineInputBorder(),
              ),
            ),
          ],
          const SizedBox(height: 24),
          _SectionHeader(
            icon: Icons.auto_stories_outlined,
            title: 'Reader',
            subtitle: 'Typography and behavior',
          ),
          const SizedBox(height: 8),
          _FontSizeRow(value: state.fontSize),
          _LineHeightRow(value: state.lineHeight),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Serif font'),
            subtitle: const Text('Off uses a sans-serif typeface'),
            value: FontFamily.fromName(state.fontFamily) == FontFamily.serif,
            onChanged: (v) => state.setFontFamily(
              v ? FontFamily.serif.name : FontFamily.sans.name,
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Show grammar notes'),
            subtitle: const Text('Display AI notes below translations'),
            value: state.showNotes,
            onChanged: state.setShowNotes,
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Auto-translate on open'),
            subtitle: const Text(
              'Translate the whole chapter when a book is opened',
            ),
            value: state.autoTranslate,
            onChanged: state.setAutoTranslate,
          ),
          const SizedBox(height: 32),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;

  const _SectionHeader({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(icon, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: theme.textTheme.titleMedium),
              Text(
                subtitle,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _FontSizeRow extends StatelessWidget {
  final double value;

  const _FontSizeRow({required this.value});

  @override
  Widget build(BuildContext context) {
    final state = context.read<AppState>();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          const Icon(Icons.format_size, size: 20),
          const SizedBox(width: 8),
          const Text('Font size'),
          Expanded(
            child: Slider(
              value: value,
              min: 14,
              max: 28,
              divisions: 14,
              label: value.toStringAsFixed(0),
              onChanged: (v) => setStateSafe(state, v),
            ),
          ),
          SizedBox(width: 32, child: Text(value.toStringAsFixed(0))),
        ],
      ),
    );
  }

  void setStateSafe(AppState state, double v) {
    state.setFontSize(v);
  }
}

class _LineHeightRow extends StatelessWidget {
  final double value;

  const _LineHeightRow({required this.value});

  @override
  Widget build(BuildContext context) {
    final state = context.read<AppState>();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          const Icon(Icons.vertical_align_center, size: 20),
          const SizedBox(width: 8),
          const Text('Line height'),
          Expanded(
            child: Slider(
              value: value,
              min: 1.2,
              max: 2.2,
              divisions: 10,
              label: value.toStringAsFixed(1),
              onChanged: (v) => state.setLineHeight(v),
            ),
          ),
          SizedBox(width: 32, child: Text(value.toStringAsFixed(1))),
        ],
      ),
    );
  }
}

class _ProviderPreset {
  final String name;
  final String baseUrl;
  final String model;
  final String keyHint;

  const _ProviderPreset({
    required this.name,
    required this.baseUrl,
    required this.model,
    required this.keyHint,
  });
}
