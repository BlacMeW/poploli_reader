/// A reader-side glossary: source term -> fixed translation, with optional
/// masking placeholders so the LLM cannot "correct" known product names.
///
/// Ported from poploli-translator (reference project), simplified:
/// - No legacy direct replacement modes: masking is the only strategy.
library;

/// One glossary mapping. A source term that must always translate to [target],
/// never translated/normalized/spaced differently by the model.
class GlossaryEntry {
  final String source;
  final String target;
  final String note; // optional hint for the model ("keep as-is", short gloss)
  final bool caseSensitive;
  final bool isRegex;
  final bool wholeWord;

  const GlossaryEntry({
    required this.source,
    required this.target,
    this.note = '',
    this.caseSensitive = false,
    this.isRegex = false,
    this.wholeWord = true,
  });

  GlossaryEntry copyWith({
    String? source,
    String? target,
    String? note,
    bool? caseSensitive,
    bool? isRegex,
    bool? wholeWord,
  }) => GlossaryEntry(
    source: source ?? this.source,
    target: target ?? this.target,
    note: note ?? this.note,
    caseSensitive: caseSensitive ?? this.caseSensitive,
    isRegex: isRegex ?? this.isRegex,
    wholeWord: wholeWord ?? this.wholeWord,
  );

  RegExp? toRegExp() {
    if (source.isEmpty) return null;
    try {
      final body = isRegex ? source : RegExp.escape(source);
      if (!wholeWord) return RegExp(body, caseSensitive: caseSensitive);
      // Unicode-aware whole-word boundary.
      return RegExp(
        r'(?<![\p{L}\p{M}\p{N}])' + body + r'(?![\p{L}\p{M}\p{N}])',
        unicode: true,
        caseSensitive: caseSensitive,
      );
    } catch (_) {
      return null; // invalid regex — ignore the entry rather than crash
    }
  }

  Map<String, dynamic> toJson() => {
    'source': source,
    'target': target,
    'note': note,
    'caseSensitive': caseSensitive,
    'isRegex': isRegex,
    'wholeWord': wholeWord,
  };

  factory GlossaryEntry.fromJson(Map<String, dynamic> json) => GlossaryEntry(
    source: json['source'] as String? ?? '',
    target: json['target'] as String? ?? '',
    note: json['note'] as String? ?? '',
    caseSensitive: json['caseSensitive'] as bool? ?? false,
    isRegex: json['isRegex'] as bool? ?? false,
    wholeWord: json['wholeWord'] as bool? ?? true,
  );
}

/// Text with glossary hits replaced by `{gN}` tokens (plus which terms were
/// hit). The model sees/returns tokens; the reader unmasks them back.
class MaskedText {
  final String text;
  final List<String> used; // source terms actually found
  final List<String> terms; // index-aligned target strings for {g0}, {g1}, ...
  MaskedText(this.text, this.used, this.terms);
}

/// The `\x00gN\x00` token a validated translation may contain.
/// Null-byte delimited so it cannot collide with literal `{gN}` in source text.
final glossaryTokenRe = RegExp(r'\x00g(\d+)\x00');

class Glossary {
  final List<GlossaryEntry> entries;
  const Glossary(this.entries);

  static const empty = Glossary([]);

  bool get isEmpty => entries.every((e) => e.source.trim().isEmpty);

  /// Longest-first so multi-word phrases win over their substrings.
  List<GlossaryEntry> _active() {
    final act = entries.where((e) => e.source.trim().isNotEmpty).toList()
      ..sort((a, b) => b.source.length.compareTo(a.source.length));
    return act;
  }

  /// Replace every hit with `\x00gN\x00`, returning the masked text + hit list.
  /// Terms are numbered by first appearance so `\x00g0\x00`, `\x00g1\x00`, ...
  /// map to the order they appear. Null-byte delimiters prevent collisions
  /// with literal `{gN}` text that may appear in the source.
  MaskedText mask(String text) {
    final act = _active();
    final byTarget = <String, int>{}; // target -> token index
    final tokens = <String>[];
    final used = <String>[];
    var out = text;

    for (final e in act) {
      final re = e.toRegExp();
      if (re == null) continue;
      var replaced = false;
      out = out.replaceAllMapped(re, (m) {
        replaced = true;
        final idx = byTarget.putIfAbsent(e.target, () => tokens.length);
        if (idx == tokens.length) tokens.add(e.target);
        return '\x00g$idx\x00';
      });
      if (replaced) used.add(e.source);
    }
    return MaskedText(out, used, tokens);
  }

  /// Put `{gN}` tokens back to their target strings (model output may return
  /// them verbatim or wrapped in punctuation/quotes).
  static String unmask(String text, List<String> terms) {
    return text.replaceAllMapped(glossaryTokenRe, (m) {
      final i = int.tryParse(m.group(1)!);
      if (i == null || i < 0 || i >= terms.length) return m.group(0)!;
      return terms[i];
    });
  }

  /// Numbers shared between two masked texts: a {gN} in [a] and {gN} in [b]
  /// stand for the same target (both were masked with this glossary).
  static Set<int> shareNumbers(String a, String b) {
    final na = glossaryTokenRe
        .allMatches(a)
        .map((m) => int.tryParse(m.group(1)!))
        .whereType<int>()
        .toSet();
    final nb = glossaryTokenRe
        .allMatches(b)
        .map((m) => int.tryParse(m.group(1)!))
        .whereType<int>()
        .toSet();
    return na.intersection(nb);
  }

  static Glossary fromJson(List<dynamic> json) => Glossary(
    json.whereType<Map<String, dynamic>>().map(GlossaryEntry.fromJson).toList(),
  );

  List<Map<String, dynamic>> toJson() =>
      entries.map((e) => e.toJson()).toList();
}
