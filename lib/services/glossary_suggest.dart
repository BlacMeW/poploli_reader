import 'glossary.dart';

/// Candidate glossary entries detected in the source text.
///
/// [count] is how many paragraphs of the chapter the term appears in — a
/// rough importance signal for ranking the suggestions.
typedef GlossarySuggestion = ({String source, int count});

/// The regexes below mirror the private ones in translation_validators.dart;
/// they are duplicated because Dart privacy is per-library and both services
/// benefit from staying dependency-free of each other.

/// Letters or combining marks (Vietnamese vowel marks etc.).
final _letter = RegExp(r'[\p{L}\p{M}]', unicode: true);

/// Addresses, emails and book identifiers, which stay as written in any
/// language and never make for meaningful glossary entries.
final _address = RegExp(
  r'''https?://[^\s<>()"']+|\bwww\.[^\s<>()"']*[^\s<>()"'.,;:!?]|[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+'''
  r'''|\b(?:ISBN|ISSN)(?:-1[03])?\s*:?\s*[0-9][0-9X\- ]*[0-9X]\b|\bdoi\s*:\s*\S+|\b10\.[0-9]{4,}/[^\s<>()"']+''',
  caseSensitive: false,
);

/// A run of words whose first word is capitalized: a proper-noun-like
/// candidate term. Single lowercase words and pure numbers are dropped.
final _capitalRun = RegExp(
  // The trailing (?![\p{L}\p{M}]) keeps a run whole ("Smith Jr") while
  // letting a match end before a digit or punctuation, so identifiers like
  // "Alpha0" still yield their letter part ("Alpha").
  r"\b[A-Z][\p{L}\p{M}'-]*(?:\s+[A-Z][\p{L}\p{M}'-]*){0,3}(?![\p{L}\p{M}])",
  unicode: true,
);

/// The word-splitting regex used to count real words in a candidate run.
final _space = RegExp(r'\s+');

/// Suggests glossary candidates from a chapter's source paragraphs.
///
/// Terms are extracted the same way as [inconsistentTermParagraphs]:
/// glossary tokens, addresses and numbers removed; only capitalized runs
/// kept; single words shorter than 3 characters dropped. A term is skipped
/// when its model translation already keeps it verbatim everywhere it
/// appears (the model handled it well without masking) or when a glossary
/// entry for it already exists (case-insensitive).
///
/// [pairs] mirrors the chapter's source/output paragraphs; [existingSources]
/// are the source terms already in the glossary. Results are sorted by the
/// number of paragraphs the term occurs in (descending), ties broken by
/// first appearance, and capped at [limit].
List<GlossarySuggestion> glossarySuggestions({
  required List<({int index, String source, String output})> pairs,
  Iterable<String> existingSources = const [],
  int limit = 10,
}) {
  final existing = existingSources
      .map((s) => s.trim().toLowerCase())
      .where((s) => s.isNotEmpty)
      .toSet();

  // term -> (paragraph count, earliest paragraph index, outputs seen)
  final stats = <String, ({int count, int first, List<String> outputs})>{};

  for (final pair in pairs) {
    if (pair.output.trim().isEmpty) continue;
    final clean = pair.source
        .replaceAll(glossaryTokenRe, ' ')
        .replaceAll(_address, ' ');
    final seen = <String>{};
    for (final m in _capitalRun.allMatches(clean)) {
      final term = m[0]!.trim();
      final words = term.split(_space).where((w) => _letter.hasMatch(w)).length;
      if (words == 1 && term.length < 3) continue; // initials, lone short words
      if (int.tryParse(term) != null) continue; // pure numbers
      if (existing.contains(term.toLowerCase())) continue; // already pinned
      if (!seen.add(term)) continue; // one count per paragraph
      final stat = stats.putIfAbsent(
        term,
        () => (count: 0, first: pair.index, outputs: const []),
      );
      stats[term] = (
        count: stat.count + 1,
        first: stat.first < pair.index ? stat.first : pair.index,
        outputs: [...stat.outputs, pair.output],
      );
    }
  }

  // Drop terms the model already keeps verbatim in every translated
  // paragraph: masking them would change nothing, so they are noise.
  final kept = <GlossarySuggestion>[];
  for (final e in stats.entries) {
    final allVerbatim = e.value.outputs.every(
      (o) => o.toLowerCase().contains(e.key.toLowerCase()),
    );
    if (allVerbatim) continue;
    kept.add((source: e.key, count: e.value.count));
  }

  // Also suggest terms that are translated inconsistently across paragraphs:
  // same source term appears with different renderings in different outputs.
  // This catches terms the model handles unevenly.
  final termRenderings = <String, Set<String>>{};
  for (final e in stats.entries) {
    final renderings = <String>{};
    for (final output in e.value.outputs) {
      final outputLower = output.toLowerCase();
      final termLower = e.key.toLowerCase();
      // Check if term appears in output (verbatim or translated)
      if (outputLower.contains(termLower)) {
        // Find the actual rendering by extracting the matching substring
        final idx = outputLower.indexOf(termLower);
        if (idx >= 0) {
          // Extract a window around the match to capture the rendering
          final start = idx.clamp(0, output.length - 1);
          final end = (idx + e.key.length).clamp(0, output.length);
          renderings.add(output.substring(start, end).trim());
        }
      }
    }
    if (renderings.length > 1) {
      // Term has multiple different renderings - suggest it
      final existing = kept.indexWhere((s) => s.source == e.key);
      if (existing >= 0) {
        // Already in list, bump its count to prioritize
        kept[existing] = (source: e.key, count: e.value.count + 1);
      } else {
        kept.add((source: e.key, count: e.value.count + 1));
      }
    }
  }

  kept.sort((a, b) {
    final c = b.count.compareTo(a.count);
    if (c != 0) return c;
    // Ties: prefer the term first seen earlier in the chapter.
    return stats[a.source]!.first.compareTo(stats[b.source]!.first);
  });
  return kept.take(limit).toList();
}
