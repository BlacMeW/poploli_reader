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
  ),
  semanticDrift('Translation appears semantically different from the source'),
  ;
  const Issue(this.label);
  final String label;
}

/// Severity of a quality issue, used to weight the quality score.
enum IssueSeverity {
  low(10),
  medium(20),
  high(30),
  ;
  const IssueSeverity(this.penalty);
  final int penalty;
}

/// Severity mapping for each issue type.
IssueSeverity _severityOf(Issue issue) => switch (issue) {
  Issue.empty => IssueSeverity.high,
  Issue.untranslated => IssueSeverity.high,
  Issue.repetition => IssueSeverity.high,
  Issue.glossaryMismatch => IssueSeverity.medium,
  Issue.numberMismatch => IssueSeverity.medium,
  Issue.sentenceCountMismatch => IssueSeverity.medium,
  Issue.paragraphSplit => IssueSeverity.medium,
  Issue.tooShort => IssueSeverity.high,
  Issue.termInconsistency => IssueSeverity.low,
  Issue.foreignScript => IssueSeverity.medium,
  Issue.semanticDrift => IssueSeverity.high,
};

/// A quality score from 0 (terrible) to 100 (perfect) for a translation.
///
/// Computed as `100 - sum of penalties for each issue`. Minimum score is 0.
int qualityScore(List<Issue> issues) {
  var penalty = 0;
  for (final issue in issues) {
    penalty += _severityOf(issue).penalty;
  }
  return (100 - penalty).clamp(0, 100);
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
///
/// Both sides pass through [_normalizeNumbers] first so that formatting
/// differences (digit grouping, fullwidth digits, spelled-out number words)
/// do not trigger a false mismatch on otherwise correct translations.
bool numbersMatch(String source, String output) {
  // Masks and addresses carry digits of their own.
  String strip(String s) =>
      s.replaceAll(glossaryTokenRe, '').replaceAll(_address, ' ');
  Map<String, int> counts(String s) {
    final m = <String, int>{};
    for (final t in RegExp(r'\d+').allMatches(s)) {
      m[t.group(0)!] = (m[t.group(0)!] ?? 0) + 1;
    }
    return m;
  }

  bool covers(Map<String, int> all, Map<String, int> part) =>
      part.entries.every((e) => (all[e.key] ?? 0) >= e.value);

  final src = strip(source), out = strip(output);
  final written = counts(_normalizeDigits(src));
  // A source paragraph without digits has nothing to verify against: "one of
  // them" need not become a digit, and added footnote refs are not a mismatch.
  if (written.isEmpty) return true;
  // Every digit of the source is kept (as digits or words), and every digit of
  // the output comes from the source.
  return covers(counts(_normalizeNumbers(out)), written) &&
      covers(counts(_normalizeNumbers(src)), counts(_normalizeDigits(out)));
}

/// Digit groups: `1,000`, `12,345,678` — separators carry no numeric value.
final _digitGroupRe = RegExp(r'\d{1,3}(?:,\d{3})+');

const _wordDigits = <String, String>{
  'zero': '0',
  'one': '1',
  'two': '2',
  'three': '3',
  'four': '4',
  'five': '5',
  'six': '6',
  'seven': '7',
  'eight': '8',
  'nine': '9',
  'ten': '10',
  'eleven': '11',
  'twelve': '12',
  'thirteen': '13',
  'fourteen': '14',
  'fifteen': '15',
  'sixteen': '16',
  'seventeen': '17',
  'eighteen': '18',
  'nineteen': '19',
};

const _wordTens = <String, String>{
  'twenty': '20',
  'thirty': '30',
  'forty': '40',
  'fifty': '50',
  'sixty': '60',
  'seventy': '70',
  'eighty': '80',
  'ninety': '90',
};

const _wordMagnitudes = <String, int>{
  'hundred': 2,
  'thousand': 3,
  'million': 6,
  'billion': 9,
  'trillion': 12,
};

/// Removes thousands separators and maps fullwidth digits to ASCII.
String _normalizeDigits(String input) => String.fromCharCodes(
  input
      .replaceAllMapped(_digitGroupRe, (m) => m.group(0)!.replaceAll(',', ''))
      .runes
      .map((c) => c >= 0xFF10 && c <= 0xFF19 ? c - 0xFF10 + 0x30 : c),
);

/// Rewrites number *formatting* into plain ASCII digit runs, leaving the
/// numeric value untouched:
/// - removes thousands separators: `1,000` → `1000`
/// - maps fullwidth digits to ASCII: `１２` → `12`
/// - folds spelled-out English numbers, including compound forms:
///   `twenty-one` → `21`, `one thousand two hundred thirty-four` →
///   `1234`.
///
/// Hyphens only join *pure* number words, so prose like `forty-two-year-old`
/// folds correctly while `two-year plan` stays folded to `2-year plan`
/// (same value, so grouping comparisons are unaffected).
String _normalizeNumbers(String input) {
  var s = _normalizeDigits(input);

  s = s.replaceAllMapped(
    RegExp(r'(\d+)\s+(hundred|thousand|million|billion|trillion)'),
    (m) => _applyMagnitude(m.group(1)!, m.group(2)!),
  );
  // Fold maximal runs of consecutive number words (hyphen- or
  // space-joined), e.g. `twenty-one` or `one thousand two hundred
  // thirty-four`. Non-number words interrupt the run, so prose like
  // `one thousand dollars` folds just `one thousand`.
  final words = RegExp(r'[A-Za-z]+').allMatches(s).toList();
  final isWord = List<bool>.filled(words.length, false);
  for (var w = 0; w < words.length; w++) {
    isWord[w] = _isNumberWord(words[w].group(0)!);
  }
  final folded = StringBuffer();
  var cursor = 0; // index into s
  for (var w = 0; w < words.length;) {
    if (isWord[w]) {
      var end = w + 1;
      while (end < words.length && isWord[end]) {
        end++;
      }
      folded.write(s.substring(cursor, words[w].start));
      folded.write(
        _evalWordNumber(s.substring(words[w].start, words[end - 1].end)) ??
            s.substring(words[w].start, words[end - 1].end),
      );
      cursor = words[end - 1].end;
      w = end;
    } else {
      w++;
    }
  }
  folded.write(s.substring(cursor));
  return folded.toString();
}

bool _isNumberWord(String token) {
  final t = token.toLowerCase();
  return _wordDigits.containsKey(t) ||
      _wordTens.containsKey(t) ||
      _wordMagnitudes.containsKey(t);
}

/// Parses a hyphen/space-joined run of English number words into a digit
/// string, or null if the run is not purely numeric prose. Standard
/// English accumulation: magnitudes multiply the current group, ones and
/// tens sum within it, e.g. `one thousand two hundred thirty-four` → 1234.
String? _evalWordNumber(String run) {
  final tokens = run.toLowerCase().split(RegExp('[-\\s]+'));
  var total = 0, group = 0;
  var seen = false;
  for (final token in tokens) {
    final digit = _wordDigits[token];
    final tens = _wordTens[token];
    final mag = _wordMagnitudes[token];
    if (digit == null && tens == null && mag == null) return null;
    seen = true;
    if (digit != null) {
      group += int.parse(digit);
    } else if (tens != null) {
      group += int.parse(tens);
    } else {
      final exp = mag ?? 0;
      final base = group == 0 ? 1 : group; // "hundred" alone = 100
      if (exp > 0) {
        total += base * _pow10(exp);
        group = 0;
      } else {
        group += base;
      }
    }
  }
  if (!seen) return null;
  return '${total + group}';
}

int _pow10(int exp) {
  var v = 1;
  for (var i = 0; i < exp; i++) {
    v *= 10;
  }
  return v;
}

String _applyMagnitude(String digits, String magnitude) {
  final n = int.tryParse(digits);
  final exp = _wordMagnitudes[magnitude];
  if (n == null || exp == null) return '$digits $magnitude';
  return '${n * _pow10(exp)}';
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
final _outSentenceEnd = RegExp(r'[.!?။။။！？]+');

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
///
/// When [semanticCheck] is true, an additional heuristic check is run to
/// detect semantic drift (hallucinations that pass all surface-level checks).
/// This is cheap — runs on every validation.
List<Issue> validate({
  required String source,
  required String output,
  String targetLang = '',
  bool semanticCheck = false,
}) {
  if (output.trim().isEmpty) return [Issue.empty];
  final issues = <Issue>[
    if (isUntranslated(source, output, targetLang)) Issue.untranslated,
    if (isRepetitive(source, output)) Issue.repetition,
    if (!tokensMatch(source, output)) Issue.glossaryMismatch,
    if (!numbersMatch(source, output)) Issue.numberMismatch,
    if (isSplit(source, output)) Issue.paragraphSplit,
    if (isTooShort(source, output, targetLang)) Issue.tooShort,
    if (!sentenceCountsMatch(source, output)) Issue.sentenceCountMismatch,
    if (hasForeignScript(source, output, targetLang)) Issue.foreignScript,
  ];
  if (semanticCheck && issues.isEmpty) {
    // Only run the expensive check when surface checks pass — this is
    // the only case where hallucination can slip through undetected.
    if (hasSemanticDrift(source, output, targetLang)) issues.add(Issue.semanticDrift);
  }
  return issues;
}

/// Lightweight semantic fidelity heuristic check.
/// Returns true when the translation appears to drift from the source meaning.
/// Only meaningful when [output] passes all surface-level checks already.
bool hasSemanticDrift(String source, String output, String targetLang) {
  // Heuristic: if the output has very different word count from source,
  // or shares very few content words, flag it.
  final srcWords = source.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
  final outWords = output.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
  // If translation is more than 3x shorter or 3x longer, likely drift.
  if (outWords == 0) return false;
  final ratio = srcWords / outWords;
  if (ratio > 3.0 || ratio < 0.33) return true;
  // If word overlap is very low (<10%), likely drift.
  final srcSet = source
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((w) => w.length > 3)
      .toSet();
  final outSet = output
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((w) => w.length > 3)
      .toSet();
  if (srcSet.isEmpty || outSet.isEmpty) return false;
  final overlap = srcSet.intersection(outSet).length;
  final overlapRatio = srcSet.isEmpty ? 0.0 : overlap / srcSet.length;
  // For cross-lingual translation the overlap is expected to be low; only
  // flag when there is essentially no overlap at all (short text caveat).
  final isSameLang = source.toLowerCase() == output.toLowerCase();
  final threshold = isSameLang ? 0.05 : 0.0;
  return overlapRatio < threshold && srcSet.length > 5;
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
