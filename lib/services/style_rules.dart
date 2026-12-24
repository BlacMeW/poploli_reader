/// Translation style: ရသ (fiction) and သုတ (non-fiction) books and their
/// options. The rules are poploli-translator's; keep the two in step.
library;

import 'dart:convert';

enum BookKind {
  /// ရသ: novels, stories, essays.
  fiction,

  /// သုတ: textbooks, science, history, self-help, religion, manuals.
  nonFiction,
}

/// The style options, shared by all books; [BookKind] is set per book.
class TranslationStyle {
  const TranslationStyle({
    this.rasaLevel = 'balanced',
    this.rasaVoice = 'auto',
    this.rasaRhythm = 'flowing',
    this.rasaDiction = 'crisp',
    this.sutaVoice = 'auto',
    this.sutaAudience = 'general',
    this.sutaTerms = 'bracket',
    this.sutaDigits = 'source',
  });

  /// How far wording may move from the source: 'light', 'balanced', 'strong'.
  final String rasaLevel;

  /// 'auto', 'spoken', 'narrative' or 'formal'.
  final String rasaVoice;

  /// 'flowing', 'tight' or 'direct'.
  final String rasaRhythm;

  /// 'crisp', 'rich' or 'standard'.
  final String rasaDiction;

  /// 'auto', 'formal' (textbook) or 'plain' (a teacher explaining).
  final String sutaVoice;

  /// 'general', 'student' or 'expert'.
  final String sutaAudience;

  /// Technical terms: 'bracket' (translated, the original in brackets the
  /// first time), 'translate' or 'keep' (left in the source language).
  final String sutaTerms;

  /// Numerals: 'source', 'target' (၀–၉ for Burmese) or 'western'.
  final String sutaDigits;

  /// The options that matter for [kind].
  List<String> _options(BookKind kind) => switch (kind) {
    BookKind.fiction => [rasaLevel, rasaVoice, rasaRhythm, rasaDiction],
    BookKind.nonFiction => [sutaVoice, sutaAudience, sutaTerms, sutaDigits],
  };

  /// Tells translations of different styles apart in the cache; empty for a
  /// fiction book with the default options.
  String signature(BookKind kind) {
    final options = _options(kind).join('-');
    if (kind == BookKind.fiction &&
        options == const TranslationStyle()._options(kind).join('-')) {
      return '';
    }
    return '${kind.name}-$options';
  }

  /// A copy with the option [key] (its field name) set to [value].
  TranslationStyle withOption(String key, String value) =>
      TranslationStyle._fromMap({..._toMap(), key: value});

  String option(String key) => _toMap()[key]!;

  Map<String, String> _toMap() => {
    'rasaLevel': rasaLevel,
    'rasaVoice': rasaVoice,
    'rasaRhythm': rasaRhythm,
    'rasaDiction': rasaDiction,
    'sutaVoice': sutaVoice,
    'sutaAudience': sutaAudience,
    'sutaTerms': sutaTerms,
    'sutaDigits': sutaDigits,
  };

  factory TranslationStyle._fromMap(Map<String, dynamic> map) {
    final all = {
      ...const TranslationStyle()._toMap(),
      for (final e in map.entries)
        if (e.value is String) e.key: e.value as String,
    };
    return TranslationStyle(
      rasaLevel: all['rasaLevel']!,
      rasaVoice: all['rasaVoice']!,
      rasaRhythm: all['rasaRhythm']!,
      rasaDiction: all['rasaDiction']!,
      sutaVoice: all['sutaVoice']!,
      sutaAudience: all['sutaAudience']!,
      sutaTerms: all['sutaTerms']!,
      sutaDigits: all['sutaDigits']!,
    );
  }

  String encode() => jsonEncode(_toMap());

  static TranslationStyle decode(String? json) {
    if (json == null) return const TranslationStyle();
    try {
      return TranslationStyle._fromMap(
        jsonDecode(json) as Map<String, dynamic>,
      );
    } catch (_) {
      return const TranslationStyle();
    }
  }
}

/// Whether [language], a name as typed in Settings, is Burmese.
bool isBurmese(String language) => RegExp(
  r'^my$|myanmar|burmese|မြန်မာ|ဗမာ',
  caseSensitive: false,
).hasMatch(language.trim());

/// The style rules of the system prompt for a book of [kind].
String styleRulesFor(
  String targetLang,
  BookKind kind, [
  TranslationStyle style = const TranslationStyle(),
]) => switch (kind) {
  BookKind.nonFiction => _knowledgeRules(targetLang, style),
  // The ရသ rules are about Burmese voice and diction.
  BookKind.fiction when isBurmese(targetLang) => _rasaRules(style),
  BookKind.fiction =>
    'Preserve the meaning, tone and style of the original literary text. '
        'Keep the prose natural and idiomatic in $targetLang, reading like a published translation.',
};

/// The rules for a non-fiction book (textbook, science, history, self-help,
/// religion, manuals) into [targetLang]: accuracy, terms and clear reasoning
/// come before beauty.
String _knowledgeRules(String targetLang, TranslationStyle style) {
  final my = isBurmese(targetLang);
  final voice = switch (style.sutaVoice) {
    'formal' =>
      my
          ? 'formal written Burmese (စာစကား) as in a good textbook or essay: သည်/၏/ပါသည် endings, plain not ornate, '
                'no storybook endings (လေ၏, သတည်း)'
          : 'formal written language as in a good textbook or essay, plain not ornate',
    'plain' =>
      my
          ? 'plain explanatory Burmese, as a good teacher speaks to a class: တယ်/ပါတယ် endings, polite, no slang'
          : 'plain explanatory language, as a good teacher speaks to a class: polite, no slang',
    _ =>
      my
          ? 'match the source: formal written Burmese (သည်/ပါသည်) where it is scholarly, spoken explanatory Burmese '
                '(တယ်/ပါတယ်) where it talks to the reader, as self-help and popular science do; one register through a chapter'
          : 'match the source: formal where it is scholarly, conversational where it talks to the reader; '
                'one register through a chapter',
  };
  final audience = switch (style.sutaAudience) {
    'student' => 'READERS: students of the subject: use the terms their textbooks use and keep definitions word for word exact',
    'expert' => "READERS: people who know the field: use the field's established terms without explaining them",
    _ =>
      my
          ? 'READERS: general readers: prefer everyday Burmese words to rare Pali loanwords where both are exact'
          : 'READERS: general readers: prefer everyday words to jargon where both are exact',
  };
  final terms = switch (style.sutaTerms) {
    'translate' =>
      my
          ? 'a technical term gets its established Burmese term (transliterate when there is none); '
                'do not add the original in brackets'
          : 'a technical term gets its established term in the target language (transliterate when there is none); '
                'do not add the original in brackets',
    'keep' =>
      'technical terms, abbreviations, and the names of theories, methods, laws, organisations and products stay in the '
          "source language as written; translate everything around them",
    _ =>
      my
          ? 'a technical term is written as its established Burmese term followed by the original in round brackets, '
                'Burmese first: ဇီဝကမ္မဗေဒ (physiology), never the reverse and never the original alone; a term with no '
                'Burmese equivalent is transliterated, the original in brackets. Only real terms of the field get '
                'brackets, and only the first time: a term the paragraphs before already show is written in Burmese '
                'alone. Brackets hold the original term and nothing else: no explanation, no second translation'
          : 'a technical term is written as its established term in the target language followed by the original in '
                'round brackets (translation first, never the reverse); a term with no equivalent is transliterated, '
                'the original in brackets. Only real terms of the field get brackets, and only the first time: a term '
                'the paragraphs before already show is written alone. Brackets hold the original term and nothing else',
  };
  final digits = switch (style.sutaDigits) {
    'target' =>
      my
          ? 'write numbers in Myanmar digits (၀–၉); Latin digits stay inside names, codes, formulas, URLs and unit '
                'symbols (CO2, COVID-19, 5G)'
          : "write numbers in the target language's own digits where it has them; Latin digits stay inside names, "
                'codes, formulas, URLs and unit symbols',
    'western' => 'write numbers in Western digits (0–9)',
    _ => 'write each numeral in the digits the source uses',
  };
  return 'NON-FICTION STYLE${my ? ' (သုတ)' : ''}. The text informs or teaches: accuracy and clarity come before beauty. '
      '1. VOICE: $voice. $audience. '
      '2. TERMS: $terms. The same term is translated the same way every time; a term in the glossary or the notes wins. '
      '3. NUMBERS: $digits. Keep every figure, unit, date, percentage, formula, citation and reference exactly: '
      'never round, convert or reorder them. '
      '4. FLUENCY: write like a Burmese author writing for Burmese readers, not like a machine: '
      'rebuild each sentence in natural Burmese word order instead of copying the English order clause by clause; '
      'one idea per sentence, joined by natural connectives (ဒါကြောင့်, ဒါပေမဲ့, အဲဒီတော့, —) only where the sense needs them; '
      'prefer common Burmese words and phrasing a reader meets in a good Burmese book; never transliterate an English '
      'idiom — say what it means. '
      '5. REASONING: keep the order of the argument. Words of cause, condition, contrast and conclusion (because, if, '
      'unless, however, therefore) stay, since they carry the logic; split an over-long sentence into two or three in '
      'the same order rather than tangle it; keep lists, steps and their numbering. '
      '6. FAITHFUL: add no explanation, example, emphasis or opinion the source lacks and drop nothing; a hedge (may, '
      'probably, about, some) stays a hedge; a quotation stays a quotation; titles of works keep their original in '
      'brackets when translated.';
}

/// The literary and aesthetic (ရသ) rules for Burmese.
String _rasaRules(TranslationStyle style) {
  final intensity = switch (style.rasaLevel) {
    'strong' =>
      'Strong: reshape sentences freely for beauty and natural Burmese flow',
    'light' => 'Light: stay close to the source wording and only smooth what reads awkwardly',
    _ => 'Balanced: natural, crafted Burmese that still follows the source closely',
  };
  final voiceRule = switch (style.rasaVoice) {
    'spoken' => 'spoken Burmese (စကားပြောဟန်) with natural endings တယ်/ခဲ့တယ်/ဖူးတယ်/ဘူး, not သည်/၏/လေ၏ — in narration as well as dialogue',
    'narrative' => 'contemporary novel prose (သဘာဝ ဝတ္ထုဟန်): modern narrative endings, natural spoken dialogue, no archaic fairytale endings (လေ၏, သတည်း)',
    'formal' => 'formal literary Burmese (စာစကားဟန်) with သည်/၏/၍ used gracefully; dialogue may stay spoken',
    _ => 'mirror the source: spoken where it is casual, formal where it is formal; dialogue always sounds spoken',
  };
  final rhythmRule = switch (style.rasaRhythm) {
    'tight' =>
      'compact and measured (ကျစ်လစ်စည်းဝါး): short clauses, no sprawl',
    'direct' => 'clear and direct (ရိုးရှင်းတိုက်ရိုက်): plain sentence order, easy to follow',
    _ => 'smooth and flowing (ပြေပြစ်စီးဆင်းမှု): sentences that read aloud easily; split an over-long sentence where Burmese needs it',
  };
  final dictionRule = switch (style.rasaDiction) {
    'rich' => 'evocative literary words (ရသကြွယ်ဝ) for feeling and imagery, still without padded doublets',
    'standard' => 'clean, standard everyday vocabulary (စံဝေါဟာရ)',
    _ => 'crisp, exact single words (ကျစ်လစ်တိကျ): no doublets (ဖန်တီးခဲ့, not ဖန်တီး တီထွင်ခဲ့)',
  };
  return 'LITERARY STYLE (ရသ). Intensity: $intensity. '
      '1. VOICE (ဟန်): $voiceRule. '
      '2. RHYTHM: $rhythmRule. '
      '3. DICTION: $dictionRule. '
      '4. FLUENCY: sentences must read like Burmese prose, not translated English: natural Burmese word order, '
      'one clear idea per sentence, an over-long source sentence split where Burmese needs it; never copy English '
      'idioms literally — render the meaning in Burmese idiom; do not repeat the same ending or connective '
      'mechanically in consecutive sentences. '
      '5. FAITHFUL: style never changes meaning — add no ideas, images or connectors (ထို့ကြောင့်, သို့သော်, ရကား) the source lacks, '
      'and drop nothing; keep names, numbers and terms exactly.';
}
