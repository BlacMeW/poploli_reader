/// Translation quality checks: each returns a human-readable [Issue] label
/// the reader can show as a flag on a paragraph and filter by.
///
/// Ported from poploli-translator (reference project) minus the Myanmar
/// rune-level repair checks, server/exception handling and inline-tag codec:
/// the reader talks to OpenAI-compatible APIs directly and paragraphs carry
/// no HTML tags, so only glossary `{gN}` token matching remains.
library;

import 'glossary.dart';

/// Why a paragraph's translation was flagged.
enum Issue {
  empty('Empty output'),
  untranslated('Still in the source language'),
  repetition('Repeats itself (generation loop)'),
  glossaryMismatch('Glossary placeholders do not match the source'),
  numberMismatch('Numbers do not match the source'),
  sentenceCountMismatch('Sentence count does not match the source'),
  paragraphSplit('Split into more than one paragraph'),
  tooShort('Much shorter than the source (truncated?)'),
  termInconsistency('Term translated inconsistently across paragraphs'),
  foreignScript(
    'Has words in another script or an emoji (Bengali, Malayalam, Arabic, 🖼…)',
  );

  const Issue(this.label);
  final String label;
}

/// Unicode ranges of target scripts. A target in this table must be mostly
/// written in its script; other targets are compared with the source instead.
final _scripts = <String, RegExp>{
  'my': RegExp(r'[က-႟]'),
  'th': RegExp(r'[฀-๿]'),
  'lo': RegExp(r'[຀-໿]'),
  'km': RegExp(r'[ក-៿]'),
  'ka': RegExp(r'[Ⴀ-ჿ]'),
  'hy': RegExp(r'[԰-֏]'),
  'el': RegExp(r'[Ͱ-Ͽ]'),
  'ru': RegExp(r'[Ѐ-ӿ]'),
  'uk': RegExp(r'[Ѐ-ӿ]'),
  'bg': RegExp(r'[Ѐ-ӿ]'),
  'ar': RegExp(r'[؀-ۿ]'),
  'fa': RegExp(r'[؀-ۿ]'),
  'ur': RegExp(r'[؀-ۿ]'),
  'he': RegExp(r'[֐-׿]'),
  'hi': RegExp(r'[ऀ-ॿ]'),
  'ne': RegExp(r'[ऀ-ॿ]'),
  'mr': RegExp(r'[ऀ-ॿ]'),
  'bn': RegExp(r'[ঀ-৿]'),
  'ta': RegExp(r'[஀-௿]'),
  'te': RegExp(r'[ఀ-౿]'),
  'ko': RegExp(r'[가-힯ᄀ-ᇿ]'),
  'ja': RegExp(r'[぀-ヿ一-鿿]'),
  'zh': RegExp(r'[一-鿿]'),
  'vi': RegExp(r'[\p{L}]'), // Latin with diacritics: handled by word overlap
};

/// A letter or a combining mark: Vietnamese vowel marks, Devanagari vowel
/// signs etc. are marks, and without them a target with a few English terms
/// counted as mostly English.
final _letter = RegExp(r'[\p{L}\p{M}]', unicode: true);

/// Web and email addresses, and book identifiers (ISBN, ISSN, DOI), which
/// stay as written in any language.
final _address = RegExp(
  r'''https?://[^\s<>()"']+|\bwww\.[^\s<>()"']*[^\s<>()"'.,;:!?]|[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+'''
  r'''|\b(?:ISBN|ISSN)(?:-1[03])?\s*:?\s*[0-9][0-9X\- ]*[0-9X]\b|\bdoi\s*:\s*\S+|\b10\.[0-9]{4,}/[^\s<>()"']+''',
  caseSensitive: false,
);

String _baseLang(String lang) => lang.toLowerCase().split(RegExp('[-_]')).first;

/// Letters only, with glossary placeholders and addresses removed.
String _letters(String s) => s
    .replaceAll(glossaryTokenRe, '')
    .replaceAll(_address, ' ')
    .split('')
    .where(_letter.hasMatch)
    .join();

/// The output is still (mostly) the source language.
bool isUntranslated(String source, String output, String targetLang) {
  final srcLetters = _letters(source);
  if (srcLetters.length < 2) return false; // numbers, initials, a lone name
  final outLetters = _letters(output);
  if (outLetters.isEmpty) return true;
  final script = _scripts[_baseLang(targetLang)];
  if (script != null) {
    final inScript = outLetters.split('').where(script.hasMatch).length;
    return inScript / outLetters.length < 0.5;
  }
  // Latin-script target: a copy of the source, or mostly the same words.
  List<String> words(String s) => s
      .replaceAll(glossaryTokenRe, '')
      .toLowerCase()
      .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
      .where((w) => w.isNotEmpty)
      .toList();
  final sw = words(source), ow = words(output);
  if (sw.length < 3) return false;
  if (sw.join(' ') == ow.join(' ')) return true;
  if (sw.length < 5) return false;
  final set = sw.toSet();
  return ow.where(set.contains).length / ow.length.clamp(1, 1 << 30) >= 0.7;
}

/// Scripts a quantized model sometimes drops a word of into a translation.
final _otherScripts = <String, RegExp>{
  for (final n in const [
    'Bengali',
    'Devanagari',
    'Malayalam',
    'Tamil',
    'Telugu',
    'Kannada',
    'Gujarati',
    'Gurmukhi',
    'Oriya',
    'Sinhala',
    'Tibetan',
    'Arabic',
    'Hebrew',
    'Syriac',
    'Thaana',
    'Han',
    'Hiragana',
    'Katakana',
    'Hangul',
    'Thai',
    'Lao',
    'Khmer',
    'Myanmar',
    'Cyrillic',
    'Greek',
    'Georgian',
    'Armenian',
    'Ethiopic',
  ])
    n: RegExp('\\p{Script=$n}', unicode: true),
};

/// Emoji and pictographs: models sometimes drop one in for an inline image
/// or a name ("Mona Lisa 🖼").
final _emoji = RegExp(
  r'[\u{1F000}-\u{1FAFF}\u{2600}-\u{27BF}\u{2B00}-\u{2BFF}]',
  unicode: true,
);

/// Latin, common punctuation and symbols, or a combining mark: allowed in
/// any translation.
final _neutral = RegExp(
  r'[\p{Script=Latin}\p{Script=Common}\p{Script=Inherited}]',
  unicode: true,
);

String _scriptNameOf(String c) => _otherScripts.entries
    .firstWhere(
      (e) => e.value.hasMatch(c),
      orElse: () => MapEntry('Other', RegExp('')),
    )
    .key;

/// The first word in [output] written in a script that belongs to neither
/// the target language, Latin (names kept in English), nor the source.
(String, String)? foreignScriptRun(
  String source,
  String output,
  String targetLang,
) {
  final target = _scripts[_baseLang(targetLang)];
  if (target == null) return null;
  bool allowed(String c) =>
      !_emoji.hasMatch(c) &&
      (!_letter.hasMatch(c) || _neutral.hasMatch(c) || target.hasMatch(c));

  String nameOf(String c) => _emoji.hasMatch(c) ? 'Emoji' : _scriptNameOf(c);
  final src = source.replaceAll(glossaryTokenRe, '');
  final inSource = {
    for (final c in src.runes.map(String.fromCharCode))
      if (!allowed(c)) nameOf(c),
  };
  final out = output
      .replaceAll(glossaryTokenRe, '')
      .replaceAll(_address, ' ')
      .runes
      .map(String.fromCharCode)
      .toList();
  for (var i = 0; i < out.length; i++) {
    if (allowed(out[i])) continue;
    final name = nameOf(out[i]);
    if (inSource.contains(name)) continue;
    var j = i;
    while (j < out.length && !allowed(out[j])) {
      j++;
    }
    return (name, out.sublist(i, j).join());
  }
  return null;
}

bool hasForeignScript(String source, String output, String targetLang) =>
    foreignScriptRun(source, output, targetLang) != null;

/// Longest consecutive repeat count of any segment of 4..60 characters.
int maxConsecutiveRepeat(String text) {
  final r = text.toLowerCase().runes.toList();
  var best = 1;
  for (var period = 4; period <= 60 && period * 2 < r.length; period++) {
    var run = 0;
    for (var i = 0; i + period < r.length; i++) {
      if (r[i] == r[i + period]) {
        run++;
        final repeats = run ~/ period + 1;
        if (repeats > best) best = repeats;
      } else {
        run = 0;
      }
    }
  }
  return best;
}

final _sentenceEnd = RegExp(
  r'[.!?\n\u104B\u0964\u3002\uFF01\uFF1F]+',
  unicode: true,
);

/// Highest number of times one sentence occurs.
int maxSentenceRepeat(String text) {
  final counts = <String, int>{};
  for (final s in text.toLowerCase().split(_sentenceEnd)) {
    final t = s.trim();
    if (t.runes.length < 4) continue;
    counts[t] = (counts[t] ?? 0) + 1;
  }
  return counts.values.fold(0, (a, b) => a > b ? a : b);
}

bool isRepetitive(String source, String output) {
  final loops =
      maxConsecutiveRepeat(output) >= 3 && maxConsecutiveRepeat(source) < 3;
  final repeats =
      maxSentenceRepeat(output) >= 3 && maxSentenceRepeat(source) < 3;
  return loops || repeats;
}

/// Glossary `{gN}` placeholders must survive the round trip: the same count
/// of each token as in the masked source.
bool tokensMatch(String source, String output) {
  Map<String, int> counts(String s) {
    final m = <String, int>{};
    for (final t in glossaryTokenRe.allMatches(s)) {
      m[t.group(0)!] = (m[t.group(0)!] ?? 0) + 1;
    }
    return m;
  }

  final a = counts(source), b = counts(output);
  if (a.length != b.length) return false;
  for (final e in a.entries) {
    if (b[e.key] != e.value) return false;
  }
  return true;
}

/// Models sometimes drop or change numbers in a translation. Word order of
/// the numbers varies across languages, so only the multiset of digit runs
/// is compared. Glossary masks (`{g0}`…) and addresses (ISBN/DOI/URL) are
/// stripped first: they carry digits of their own that are not part of the
/// prose.
bool numbersMatch(String source, String output) {
  Map<String, int> counts(String s) {
    final m = <String, int>{};
    for (final t in RegExp(
      r'\d+',
    ).allMatches(s.replaceAll(glossaryTokenRe, '').replaceAll(_address, ' '))) {
      m[t.group(0)!] = (m[t.group(0)!] ?? 0) + 1;
    }
    return m;
  }

  final a = counts(source), b = counts(output);
  // A source paragraph without numbers has nothing to verify against;
  // digits the model adds (footnote refs etc.) are not a mismatch.
  if (a.isEmpty) return true;
  if (a.length != b.length) return false;
  for (final e in a.entries) {
    if (b[e.key] != e.value) return false;
  }
  return true;
}

final _blockTag = RegExp(r'</?(p|div|br|h[1-6]|li)\b', caseSensitive: false);

bool isSplit(String source, String output) {
  final nl = '\n'.allMatches(output.trim()).length;
  return nl > '\n'.allMatches(source.trim()).length ||
      (_blockTag.hasMatch(output) && !_blockTag.hasMatch(source));
}

/// How long a full translation into a language usually is, in letters and
/// marks per source letter. Other targets use 1.
const _lengthRatio = {'my': 1.4};

final _srcSentenceEnd = RegExp(r'''[.!?]+["'”’)…\]]*\s+''');
final _outSentenceEnd = RegExp(r'[.!?။।。！？]+');

/// Pieces of [text] between sentence ends with at least [minWords] words, so
/// "J. C." initials and numbering do not count as sentences.
int _sentences(String text, RegExp end, int minWords) => text
    .replaceAll(glossaryTokenRe, 'X')
    .split(end)
    .where(
      (p) =>
          p.trim().runes.length >= 4 &&
          p.trim().split(RegExp(r'\s+')).length >= minWords,
    )
    .length;

/// A translation that left part of a long source out: models often translate
/// the first sentence or two of a paragraph and stop. Leans to flagging.
bool isTooShort(String source, String output, [String targetLang = '']) {
  final n = _letters(source).runes.length, m = _letters(output).runes.length;
  if (n >= 40 && m * 5 < n) return true;
  if (n < 60) return false;
  final base = _lengthRatio[_baseLang(targetLang)] ?? 1.0;
  final ratio = m / n;
  if (ratio < base / 2) return true;
  final ss = _sentences(source, _srcSentenceEnd, 3);
  return ss >= 3 &&
      _sentences(output, _outSentenceEnd, 1) * 2 <= ss &&
      ratio < base * 0.8;
}

/// A translation whose sentence count has ballooned relative to the source:
/// the model started repeating itself. Unlike [isTooShort] this ignores total
/// length, so it catches duplication even when the lengths look plausible.
/// Pure drops and small inputs are deliberately skipped: drops are reported
/// by [isTooShort] (which names the more actionable issue), and short texts
/// or texts with few real sentences have unreliable punctuation.
bool sentenceCountsMatch(String source, String output) {
  final ss = _sentences(source, _srcSentenceEnd, 3);
  final os = _sentences(output, _outSentenceEnd, 1);
  if (ss < 3 || os < 2) return true;
  // Very short paragraphs are common with short sentences (dialogue,
  // lists, haiku). Only apply the count check once there is enough text
  // that dropping or duplicating sentences is clearly anomalous.
  if (_letters(source).runes.length < 100) return true;
  // Pure drops (few output sentences) with enough text are already caught
  // by isTooShort, which reports the more actionable issue. Stay out of
  // that lane to avoid double-flagging; this check specializes in
  // duplication, which length ratios cannot see.
  if (os * 2 <= ss) return true;
  return !(os >= 6 && ss >= 3 && os >= ss * 2);
}

/// All quality issues of a translation. [source] and [output] must be in the
/// masked (token) form the model saw/returned.
List<Issue> validate({
  required String source,
  required String output,
  String targetLang = '',
}) {
  if (output.trim().isEmpty) return [Issue.empty];
  return [
    if (isUntranslated(source, output, targetLang)) Issue.untranslated,
    if (isRepetitive(source, output)) Issue.repetition,
    if (!tokensMatch(source, output)) Issue.glossaryMismatch,
    if (!numbersMatch(source, output)) Issue.numberMismatch,
    if (isSplit(source, output)) Issue.paragraphSplit,
    if (isTooShort(source, output, targetLang)) Issue.tooShort,
    if (!sentenceCountsMatch(source, output)) Issue.sentenceCountMismatch,
    if (hasForeignScript(source, output, targetLang)) Issue.foreignScript,
  ];
}

/// A run of words whose first word is capitalized: a proper-noun-like
/// candidate term. Single lowercase words and pure numbers are dropped.
final _capitalRun = RegExp(
  r"\b[A-Z][\p{L}\p{M}'-]*(?:\s+[\p{L}\p{M}'-]+){0,3}\b",
  unicode: true,
);

/// Paragraphs whose translation renders a source term inconsistently with
/// the rest of the chapter.
///
/// Terms are extracted from the SOURCE of each paragraph (glossary tokens,
/// addresses, numbers and single lowercase words removed; only capitalized
/// or multi-word runs are kept). For every term appearing in the chapter's
/// translated paragraphs, we classify each paragraph as keeping the term
/// verbatim (the term occurs case-insensitively in the output) or as
/// translating it away (the term is absent from the output). The majority
/// classification wins (ties resolved by earliest first appearance); the
/// minority paragraphs are flagged for review. This catches translations
/// that mix kept-verbatim proper nouns with translated-away ones.
Set<int> inconsistentTermParagraphs({
  required List<({int index, String source, String output})> pairs,
}) {
  // term -> classification ('verbatim' | 'translated') -> paragraph ids
  final renderings = <String, Map<String, List<int>>>{};
  final candidates = <int, Set<String>>{};

  for (final pair in pairs) {
    if (pair.output.trim().isEmpty) continue;
    final clean = pair.source
        .replaceAll(glossaryTokenRe, ' ')
        .replaceAll(_address, ' ');
    final terms = <String>{};
    for (final m in _capitalRun.allMatches(clean)) {
      final term = m[0]!.trim();
      final words = term
          .split(RegExp(r'\s+'))
          .where((w) => _letter.hasMatch(w))
          .length;
      if (words == 1 && term.length < 3) continue; // initials, lone short words
      if (int.tryParse(term) != null) continue; // pure numbers
      terms.add(term);
    }
    if (terms.isEmpty) continue;
    candidates[pair.index] = terms;
    final outLower = pair.output.toLowerCase();
    for (final term in terms) {
      // Classify: the term is kept verbatim when it occurs case-insensitively
      // in the output; otherwise it was translated away. Substring-matching
      // (rather than comparing extracted renderings) means a term can never
      // have two 'verbatim' renderings, so 'verbatim' vs 'translated' is the
      // only meaningful split for flagging inconsistency.
      final termLower = term.toLowerCase();
      final key = outLower.contains(termLower) ? 'verbatim' : 'translated';
      renderings.putIfAbsent(term, () => {});
      final byRendering = renderings[term]!;
      byRendering.putIfAbsent(key, () => []).add(pair.index);
    }
  }

  final flagged = <int>{};
  for (final entry in renderings.entries) {
    final byRendering = entry.value;
    // More than one rendering means the term spans multiple paragraphs and
    // is rendered inconsistently; a single rendering is always consistent.
    if (byRendering.length < 2) continue;
    // Majority rendering: most occurrences; ties resolved by earliest first
    // appearance across the chapter.
    final ranked = byRendering.entries.toList()
      ..sort((a, b) {
        final c = b.value.length.compareTo(a.value.length);
        if (c != 0) return c;
        return a.value.first.compareTo(b.value.first);
      });
    final majority = ranked.first;
    for (final other in ranked.skip(1)) {
      for (final id in other.value) {
        // Skip paragraphs that already render the term in the majority way.
        final ids = byRendering[majority.key]!;
        if (!ids.contains(id)) flagged.add(id);
      }
    }
  }

  // Only flag paragraphs that actually had candidate terms and an output.
  flagged.removeWhere((i) => !candidates.containsKey(i));
  return flagged;
}
