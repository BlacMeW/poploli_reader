/// Splits a paragraph into sentences so each one can be translated and shown
/// on its own.
library;

/// Longest text sent as one sentence; longer ones are cut at a comma or space.
const int maxSentenceChars = 600;

/// Shorter pieces ("Oh!", "No.") are translated together with the next
/// sentence: alone they carry too little meaning.
const int minSentenceChars = 12;

const _spacedEnds = '.!?…؟';
const _directEnds = '။।。！？';
const _closers = '"\'”’)]»」』）';

/// Words whose full stop does not end a sentence.
const _abbreviations = {
  'mr', 'mrs', 'ms', 'dr', 'prof', 'st', 'gen', 'col', 'capt', 'lt', 'sgt', //
  'rev', 'hon', 'messrs', 'mme', 'mlle', 'vs', 'vol', 'fig', 'e.g', 'i.e',
};

final _space = RegExp(r'\s');
final _lowercase = RegExp(r'\p{Ll}', unicode: true);
final _lastWord = RegExp(r'([\p{L}.]+)$', unicode: true);
final _softBreak = RegExp(r'[\s,;:၊，、；]');

/// A line break inside a paragraph (a heading above its text, an address)
/// always separates sentences.
List<String> splitSentences(String text) => [
  for (final line in text.split('\n')) ..._splitLine(line),
];

List<String> _splitLine(String text) {
  final raw = <String>[];
  var start = 0;
  var i = 0;
  while (i < text.length) {
    if (!_isEnd(text[i])) {
      i++;
      continue;
    }
    final firstEnd = i;
    var direct = false;
    while (i < text.length && _isEnd(text[i])) {
      direct = direct || _directEnds.contains(text[i]);
      i++;
    }
    final afterEnds = i;
    while (i < text.length && _closers.contains(text[i])) {
      i++;
    }
    final quoted = i > afterEnds;
    if (i < text.length) {
      final spaced = _space.hasMatch(text[i]);
      // "3.14", "a.m.", and a quote that runs on into its sentence.
      if (!spaced && (!direct || quoted)) continue;
      // `"Really?" he asked.` is one sentence.
      final rest = text.substring(i).trimLeft();
      if (rest.isNotEmpty && _lowercase.matchAsPrefix(rest) != null) continue;
      if (afterEnds - firstEnd == 1 &&
          text[firstEnd] == '.' &&
          _isAbbreviation(text.substring(start, firstEnd))) {
        continue;
      }
    }
    raw.add(text.substring(start, i));
    start = i;
  }
  raw.add(text.substring(start));

  final out = <String>[];
  var carry = '';
  for (final piece in raw) {
    final sentence = '$carry${piece.trim()}'.trim();
    carry = '';
    if (sentence.isEmpty) continue;
    if (sentence.length < minSentenceChars) {
      carry = '$sentence ';
      continue;
    }
    out.addAll(_cutLong(sentence));
  }
  final tail = carry.trim();
  if (tail.isNotEmpty) {
    if (out.isEmpty) {
      out.add(tail);
    } else {
      out.last = '${out.last} $tail';
    }
  }
  return out;
}

bool _isEnd(String c) => _spacedEnds.contains(c) || _directEnds.contains(c);

bool _isAbbreviation(String before) {
  final word = _lastWord.firstMatch(before)?.group(1);
  if (word == null) return false;
  // An initial, as in "J. Smith"; "I" is far more often the pronoun.
  if (word.length == 1) return word != 'I' && word.toUpperCase() == word;
  return _abbreviations.contains(word.toLowerCase());
}

List<String> _cutLong(String sentence) {
  final out = <String>[];
  var rest = sentence;
  while (rest.length > maxSentenceChars) {
    final soft = rest.lastIndexOf(_softBreak, maxSentenceChars - 1);
    var cut = soft > 0 ? soft + 1 : maxSentenceChars;
    if (soft <= 0) {
      // Never cut a glossary token ({g12}) in two.
      final open = rest.lastIndexOf('{', cut - 1);
      if (open > 0 && rest.indexOf('}', open) >= cut) cut = open;
    }
    out.add(rest.substring(0, cut).trim());
    rest = rest.substring(cut).trim();
  }
  if (rest.isNotEmpty) out.add(rest);
  return out;
}
