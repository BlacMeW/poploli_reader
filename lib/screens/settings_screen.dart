import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../models/models.dart';
import '../services/llm_client.dart';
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
  late final TextEditingController _chunkBudgetCtrl;
  late final TextEditingController _chunkParagraphsCtrl;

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
    ),
    _ProviderPreset(
      name: 'Groq',
      baseUrl: 'https://api.groq.com/openai/v1',
      model: 'llama-3.3-70b-versatile',
    ),
    _ProviderPreset(
      name: 'OpenRouter',
      baseUrl: 'https://openrouter.ai/api/v1',
      model: 'openai/gpt-4o-mini',
    ),
    _ProviderPreset(
      name: 'Ollama',
      baseUrl: 'http://localhost:11434/v1',
      model: 'llama3.1',
    ),
    _ProviderPreset(
      name: 'oMLX (local)',
      baseUrl: 'http://localhost:8000/v1',
      model: '',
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
    _chunkBudgetCtrl = TextEditingController(
      text: config.chunkCharBudget.toString(),
    );
    _chunkParagraphsCtrl = TextEditingController(
      text: config.chunkMaxParagraphs.toString(),
    );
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
    _chunkBudgetCtrl.dispose();
    _chunkParagraphsCtrl.dispose();
    super.dispose();
  }

  void _applyPreset(_ProviderPreset preset) {
    setState(() {
      _baseUrlCtrl.text = preset.baseUrl;
      _modelCtrl.text = preset.model;
      // The API key is optional, so presets no longer fill a placeholder.
      // Local providers (oMLX/Ollama) work fine with an empty key.
    });
  }

  bool _testing = false;
  _TestResult? _testResult;

  bool _fetchingModels = false;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final colors = context.colors;
    final texts = context.texts;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton.tonal(
              onPressed: _saving ? null : _save,
              child: Text(_saving ? 'Saving…' : 'Save'),
            ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
        children: [
          _SectionHeader(
            icon: Icons.auto_awesome_rounded,
            title: 'AI translation',
            subtitle: state.aiConfigured
                ? 'Configured — ${state.llmConfig.model}'
                : 'Not configured yet',
          ),
          const SizedBox(height: 12),
          Container(
            decoration: BoxDecoration(
              color: colors.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: AppColors.hairline),
            ),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Provider preset',
                  style: texts.labelMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final preset in _presets)
                      _presetChip(preset, state.llmConfig.baseUrl),
                  ],
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _baseUrlCtrl,
                  onChanged: (_) {
                    if (_testResult != null) setState(() => _testResult = null);
                  },
                  decoration: _fieldDecoration(
                    label: 'Base URL',
                    hint: 'https://api.openai.com/v1',
                    icon: Icons.dns_rounded,
                  ),
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _apiKeyCtrl,
                  onChanged: (_) {
                    if (_testResult != null) setState(() => _testResult = null);
                  },
                  decoration: _fieldDecoration(
                    label: 'API key (optional)',
                    hint: 'Leave empty for local providers',
                    icon: Icons.key_rounded,
                  ),
                  obscureText: true,
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _modelCtrl,
                  onChanged: (_) {
                    if (_testResult != null) setState(() => _testResult = null);
                  },
                  decoration: _fieldDecoration(
                    label: 'Model',
                    hint: 'gpt-4o-mini',
                    icon: Icons.memory_rounded,
                  ),
                  autocorrect: false,
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _testing ? null : _testConnection,
                        icon: _testing
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.wifi_tethering_rounded, size: 18),
                        label: Text(_testing ? 'Testing…' : 'Test connection'),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          side: BorderSide(color: colors.outlineVariant),
                          foregroundColor: colors.onSurface,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _fetchingModels ? null : _fetchModels,
                        icon: _fetchingModels
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.download_rounded, size: 18),
                        label: Text(
                          _fetchingModels ? 'Fetching…' : 'Fetch models',
                          overflow: TextOverflow.ellipsis,
                        ),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          side: BorderSide(color: colors.outlineVariant),
                          foregroundColor: colors.onSurface,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                if (_testResult != null) ...[
                  const SizedBox(height: 12),
                  _TestResultBanner(result: _testResult!),
                ],
                const SizedBox(height: 12),
                Text(
                  'Local providers: start the server first, e.g. '
                  '"omlx serve" (default http://localhost:8000/v1) '
                  'or "ollama serve".',
                  style: texts.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          _SectionHeader(
            icon: Icons.translate_rounded,
            title: 'Translation language',
            subtitle: 'Target language for AI translations',
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            initialValue: _customLanguage ? null : _targetLanguage,
            decoration: _fieldDecoration(
              label: 'Target language',
              icon: Icons.language_rounded,
            ),
            dropdownColor: colors.surfaceBright,
            borderRadius: BorderRadius.circular(14),
            items: [
              for (final lang in _languages)
                DropdownMenuItem(value: lang, child: Text(lang)),
              const DropdownMenuItem(
                value: '__custom__',
                child: Text('Other…'),
              ),
            ],
            onChanged: (value) {
              setState(() {
                if (value == '__custom__') {
                  _customLanguage = true;
                } else if (value != null) {
                  _customLanguage = false;
                  _targetLanguage = value;
                }
                _testResult = null;
              });
            },
          ),
          if (_customLanguage) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _customLangCtrl,
              onChanged: (_) {
                if (_testResult != null) setState(() => _testResult = null);
              },
              decoration: _fieldDecoration(
                label: 'Language name (English)',
                hint: 'e.g. Italian',
                icon: Icons.edit_rounded,
              ),
            ),
          ],
          const SizedBox(height: 28),
          _SectionHeader(
            icon: Icons.science_rounded,
            title: 'Chunked translation',
            subtitle: 'How long texts are split for AI translation',
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _chunkBudgetCtrl,
                  decoration: _fieldDecoration(
                    label: 'Chunk size (characters)',
                    hint: '4000',
                    icon: Icons.straighten_rounded,
                  ),
                  keyboardType: TextInputType.number,
                  autocorrect: false,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _chunkParagraphsCtrl,
                  decoration: _fieldDecoration(
                    label: 'Max paragraphs / chunk',
                    hint: '4',
                    icon: Icons.notes_rounded,
                  ),
                  keyboardType: TextInputType.number,
                  autocorrect: false,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            'Long chapters are translated piece by piece, and each piece '
            'appears on screen as soon as it finishes. Smaller values mean '
            'translations show up sooner, but need more AI calls. '
            'Set paragraphs to 1 to get them strictly one at a time. '
            'Minimums: 500 characters and 1 paragraph.',
            style: texts.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 28),
          _SectionHeader(
            icon: Icons.auto_stories_rounded,
            title: 'Reader',
            subtitle: 'Typography and behavior',
          ),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: colors.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: AppColors.hairline),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Column(
              children: [
                _FontSizeRow(value: state.fontSize),
                Divider(height: 1, color: colors.onSurface.withValues(alpha: 0.06)),
                _LineHeightRow(value: state.lineHeight),
                Divider(height: 1, color: colors.onSurface.withValues(alpha: 0.06)),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Serif font'),
                  subtitle: const Text('Off uses a sans-serif typeface'),
                  value: FontFamily.fromName(state.fontFamily) == FontFamily.serif,
                  onChanged: (v) => state.setFontFamily(
                    v ? FontFamily.serif.name : FontFamily.sans.name,
                  ),
                ),
                Divider(height: 1, color: colors.onSurface.withValues(alpha: 0.06)),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Show grammar notes'),
                  subtitle: const Text('Display AI notes below translations'),
                  value: state.showNotes,
                  onChanged: state.setShowNotes,
                ),
                Divider(height: 1, color: colors.onSurface.withValues(alpha: 0.06)),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Auto-translate on open'),
                  subtitle: const Text(
                    'Translate the whole chapter when a book is opened',
                  ),
                  value: state.autoTranslate,
                  onChanged: state.setAutoTranslate,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _presetChip(_ProviderPreset preset, String currentBaseUrl) {
    final isActive = _baseUrlCtrl.text.trim() == preset.baseUrl;
    return ActionChip(
      label: Text(preset.name),
      avatar: Icon(
        isActive ? Icons.check_circle_rounded : Icons.cloud_outlined,
        size: 16,
        color: isActive ? context.colors.primary : null,
      ),
      backgroundColor: isActive
          ? context.colors.primary.withValues(alpha: 0.18)
          : context.colors.surfaceBright,
      side: isActive
          ? BorderSide(color: context.colors.primary.withValues(alpha: 0.5))
          : BorderSide(color: AppColors.hairline),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
      onPressed: () => _applyPreset(preset),
    );
  }

  InputDecoration _fieldDecoration({
    required String label,
    String? hint,
    required IconData icon,
  }) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      prefixIcon: Icon(icon, size: 20),
      filled: true,
      fillColor: context.colors.surfaceBright,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: AppColors.hairline),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: context.colors.primary, width: 1.5),
      ),
    );
  }

  Future<void> _testConnection() async {
    final config = LlmConfig(
      baseUrl: _baseUrlCtrl.text.trim(),
      apiKey: _apiKeyCtrl.text.trim(),
      model: _modelCtrl.text.trim(),
      targetLanguageName: _targetLanguage,
    );
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final client = LlmClient();
    try {
      final reply = await client.testConnection(config: config);
      if (!mounted) return;
      setState(() => _testResult = _TestResult.ok(reply));
    } on LlmException catch (e) {
      if (!mounted) return;
      setState(() => _testResult = _TestResult.failed(e.message));
    } finally {
      client.dispose();
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _fetchModels() async {
    final config = LlmConfig(
      baseUrl: _baseUrlCtrl.text.trim(),
      apiKey: _apiKeyCtrl.text.trim(),
      model: _modelCtrl.text.trim(),
      targetLanguageName: _targetLanguage,
    );
    setState(() {
      _fetchingModels = true;
      _testResult = null;
    });
    final client = LlmClient();
    List<String> models;
    try {
      models = await client.listModels(config: config);
    } on LlmException catch (e) {
      if (!mounted) return;
      setState(() => _testResult = _TestResult.failed(e.message));
      return;
    } finally {
      client.dispose();
      if (mounted) setState(() => _fetchingModels = false);
    }
    if (!mounted) return;

    if (models.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'No models found. Load or serve a model on the server first '
            '(e.g. "omlx serve --model <path>").',
          ),
        ),
      );
      return;
    }

    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        final colors = Theme.of(sheetContext).colorScheme;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                child: Text(
                  'Available models (${models.length})',
                  style: Theme.of(sheetContext).textTheme.titleMedium,
                ),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: models.length,
                  itemBuilder: (_, index) {
                    final id = models[index];
                    final isSelected = id == _modelCtrl.text.trim();
                    return ListTile(
                      leading: Icon(
                        isSelected
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_unchecked_rounded,
                        color: isSelected ? colors.primary : colors.outline,
                      ),
                      title: Text(id),
                      onTap: () => Navigator.of(sheetContext).pop(id),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );

    if (!mounted || picked == null) return;
    setState(() {
      _modelCtrl.text = picked;
      if (_testResult != null) _testResult = null;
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
        chunkCharBudget:
            int.tryParse(_chunkBudgetCtrl.text.trim()) ??
                state.llmConfig.chunkCharBudget,
        chunkMaxParagraphs:
            int.tryParse(_chunkParagraphsCtrl.text.trim()) ??
                state.llmConfig.chunkMaxParagraphs,
      ),
    );
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Settings saved')),
    );
  }
}

class _TestResult {
  final bool success;
  final String message;

  const _TestResult({required this.success, required this.message});

  factory _TestResult.ok(String reply) =>
      _TestResult(success: true, message: 'Connection OK — model replied: "$reply"');

  factory _TestResult.failed(String message) =>
      _TestResult(success: false, message: 'Connection failed: $message');
}

class _TestResultBanner extends StatelessWidget {
  final _TestResult result;

  const _TestResultBanner({required this.result});

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final bg = result.success
        ? colors.primary.withValues(alpha: 0.12)
        : colors.errorContainer.withValues(alpha: 0.4);
    final fg = result.success ? colors.primary : colors.error;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: fg.withValues(alpha: 0.3)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            result.success
                ? Icons.check_circle_rounded
                : Icons.error_outline_rounded,
            size: 18,
            color: fg,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: SelectableText(
              result.message,
              style: context.texts.bodySmall?.copyWith(
                color: result.success ? colors.onSurface : colors.onErrorContainer,
                height: 1.35,
              ),
            ),
          ),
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
    final colors = context.colors;
    final texts = context.texts;
    return Row(
      children: [
        Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: colors.primary.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(icon, color: colors.primary, size: 20),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: texts.titleMedium),
              Text(
                subtitle,
                style: texts.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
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
          Icon(Icons.format_size_rounded, size: 20, color: context.colors.onSurfaceVariant),
          const SizedBox(width: 10),
          const Text('Font size'),
          Expanded(
            child: Slider(
              value: value,
              min: 14,
              max: 28,
              divisions: 14,
              label: value.toStringAsFixed(0),
              onChanged: (v) => state.setFontSize(v),
            ),
          ),
          _ValueChip(label: value.toStringAsFixed(0)),
        ],
      ),
    );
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
          Icon(Icons.vertical_align_center_rounded, size: 20, color: context.colors.onSurfaceVariant),
          const SizedBox(width: 10),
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
          _ValueChip(label: value.toStringAsFixed(1)),
        ],
      ),
    );
  }
}

class _ValueChip extends StatelessWidget {
  final String label;

  const _ValueChip({required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 44,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: context.colors.surfaceBright,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: context.texts.labelMedium,
      ),
    );
  }
}

class _ProviderPreset {
  final String name;
  final String baseUrl;
  final String model;

  const _ProviderPreset({
    required this.name,
    required this.baseUrl,
    required this.model,
  });
}
