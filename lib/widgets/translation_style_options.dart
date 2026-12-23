import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../services/style_rules.dart';
import '../state/app_state.dart';

typedef _Choice = ({String value, String label, String hint});
typedef _Group = ({String key, String title, List<_Choice> choices});

const _fiction = <_Group>[
  (
    key: 'rasaVoice',
    title: 'ဟန် · Voice',
    choices: [
      (value: 'auto', label: 'As the source', hint: 'မူရင်းအတိုင်း'),
      (value: 'spoken', label: 'Spoken', hint: 'စကားပြောဟန်: တယ်/ခဲ့တယ်/ဘူး'),
      (value: 'narrative', label: 'Narrative', hint: 'သဘာဝ ဝတ္ထုဟန်'),
      (value: 'formal', label: 'Formal', hint: 'စာစကားဟန်: သည်/၏/၍'),
    ],
  ),
  (
    key: 'rasaRhythm',
    title: 'ရစ်သမ် · Rhythm',
    choices: [
      (value: 'flowing', label: 'Flowing', hint: 'ပြေပြစ်စီးဆင်းမှု'),
      (value: 'tight', label: 'Tight', hint: 'ကျစ်လစ်စည်းဝါး'),
      (value: 'direct', label: 'Direct', hint: 'ရိုးရှင်းတိုက်ရိုက်'),
    ],
  ),
  (
    key: 'rasaDiction',
    title: 'စကားလုံး · Diction',
    choices: [
      (value: 'crisp', label: 'Crisp', hint: 'ကျစ်လစ်တိကျ: no doublets'),
      (value: 'rich', label: 'Rich', hint: 'ရသကြွယ်ဝ: evocative words'),
      (value: 'standard', label: 'Standard', hint: 'စံဝေါဟာရ'),
    ],
  ),
  (
    key: 'rasaLevel',
    title: 'အနုအလှ · Intensity',
    choices: [
      (value: 'light', label: 'Light', hint: 'Close to the source wording'),
      (value: 'balanced', label: 'Balanced', hint: 'သဘာဝကျကျ ပြေပြစ်မှု'),
      (value: 'strong', label: 'Strong', hint: 'Free wording, same meaning'),
    ],
  ),
];

const _nonFiction = <_Group>[
  (
    key: 'sutaVoice',
    title: 'ဟန် · Voice',
    choices: [
      (value: 'auto', label: 'As the source', hint: 'မူရင်းအတိုင်း'),
      (value: 'formal', label: 'Textbook', hint: 'စာစကား: သည်/၏/ပါသည်'),
      (value: 'plain', label: 'Teacher', hint: 'ရှင်းပြဟန်: တယ်/ပါတယ်'),
    ],
  ),
  (
    key: 'sutaAudience',
    title: 'စာဖတ်သူ · Readers',
    choices: [
      (value: 'general', label: 'General', hint: 'အများပြည်သူ'),
      (value: 'student', label: 'Students', hint: 'ကျောင်းသား'),
      (value: 'expert', label: 'Experts', hint: 'ကျွမ်းကျင်သူ'),
    ],
  ),
  (
    key: 'sutaTerms',
    title: 'ဝေါဟာရ · Technical terms',
    choices: [
      (
        value: 'bracket',
        label: 'Translated (original)',
        hint: 'The original in brackets the first time',
      ),
      (value: 'translate', label: 'Translated only', hint: 'No brackets'),
      (value: 'keep', label: 'Keep original', hint: 'မူရင်းအတိုင်း'),
    ],
  ),
  (
    key: 'sutaDigits',
    title: 'ဂဏန်း · Numbers',
    choices: [
      (value: 'source', label: 'As written', hint: 'မူရင်းအတိုင်း'),
      (value: 'target', label: 'Myanmar digits (၁၂၃)', hint: 'မြန်မာဂဏန်း'),
      (value: 'western', label: '123', hint: 'Western digits'),
    ],
  ),
];

/// The ရသ or သုတ options of the open book's type, folded until asked for.
class TranslationStyleOptions extends StatelessWidget {
  const TranslationStyleOptions({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final colors = context.colors;
    final texts = context.texts;
    final fiction = state.bookKind == BookKind.fiction;
    final language = state.llmConfig.targetLanguageName;
    if (fiction && !isBurmese(language)) {
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Text(
          'The ရသ options are for translations into Myanmar; '
          'the target language is $language.',
          style: texts.bodySmall?.copyWith(color: colors.onSurfaceVariant),
        ),
      );
    }
    final style = state.translationStyle;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 8),
      shape: const Border(),
      collapsedShape: const Border(),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: Text(
        fiction ? 'ရသ options' : 'သုတ options',
        style: texts.labelLarge,
      ),
      subtitle: Text(
        fiction
            ? 'Voice, rhythm and word choice'
            : 'Voice, readers, terms and numbers',
        style: texts.bodySmall?.copyWith(color: colors.onSurfaceVariant),
      ),
      children: [
        for (final group in fiction ? _fiction : _nonFiction) ...[
          const SizedBox(height: 10),
          Text(group.title, style: texts.labelMedium),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final choice in group.choices)
                _chip(
                  context,
                  choice,
                  selected: style.option(group.key) == choice.value,
                  onSelected: () => state.setTranslationStyle(
                    style.withOption(group.key, choice.value),
                  ),
                ),
            ],
          ),
        ],
        const SizedBox(height: 12),
        Text(
          'Each style keeps its own translations. The page is translated '
          'again in a new style; switching back shows the earlier one.',
          style: texts.bodySmall?.copyWith(color: colors.onSurfaceVariant),
        ),
      ],
    );
  }

  Widget _chip(
    BuildContext context,
    _Choice choice, {
    required bool selected,
    required VoidCallback onSelected,
  }) {
    final colors = context.colors;
    return ChoiceChip(
      label: Text(choice.label),
      tooltip: choice.hint,
      selected: selected,
      showCheckmark: false,
      labelStyle: TextStyle(
        color: selected ? colors.onPrimaryContainer : colors.onSurface,
      ),
      backgroundColor: Colors.transparent,
      selectedColor: colors.primaryContainer,
      side: BorderSide(
        color: selected ? colors.primary : colors.outlineVariant,
      ),
      onSelected: (_) => onSelected(),
    );
  }
}
