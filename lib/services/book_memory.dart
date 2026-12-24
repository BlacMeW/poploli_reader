import 'dart:convert';

// Book memory: carry previously translated paragraphs into the prompt as
// terminology/tone context, and build AI-drafted book-wide notes.
//
// Generalized from poploli-translator's book memory (no language-specific
// ADDRESS rules; notes are drafted in English for the reader's helper UI).

typedef TranslatedPair = ({String source, String translation});

const int defaultMemoryPairs = 2;
const int maxMemoryPairs = 8;
const int memoryPairChars = 1200;
const int notesLimit = 1500;

/// Collects up to [count] previously translated paragraphs before [index].
///
/// [sameChapter] should return true when the given chapter index is still
/// part of the current translation unit; the walk stops at the first chapter
/// where it returns false so context never crosses chapter boundaries.
/// Empty/untranslated pairs are skipped (bounded extra attempts), and the
/// total collected text stays within [maxChars].
({List<TranslatedPair> pairs, int first}) previousPairs({
  required int index,
  int count = defaultMemoryPairs,
  required bool Function(int chapterIndex) sameChapter,
  required TranslatedPair? Function(int paragraphIndex) pairAt,
  int maxChars = memoryPairChars,
}) {
  final pairs = <TranslatedPair>[];
  var chars = 0;
  var skipped = 0;
  final limit = count + 4;
  var lastConsumed = index; // index right after the last pair/skip we passed
  for (var i = index - 1; i >= 0; i--) {
    if (skipped > limit) break;
    if (!sameChapter(i)) break;
    final pair = pairAt(i);
    if (pair == null) {
      skipped++;
      lastConsumed = i;
      continue;
    }
    final source = pair.source.trim();
    final translation = pair.translation.trim();
    if (source.isEmpty || translation.isEmpty || translation == source) {
      skipped++;
      lastConsumed = i;
      continue;
    }
    if (chars + source.length + translation.length > maxChars &&
        pairs.isNotEmpty) {
      break;
    }
    chars += source.length + translation.length;
    pairs.insert(0, (source: source, translation: translation));
    lastConsumed = i;
    if (pairs.length >= count) break;
  }
  return (pairs: pairs, first: lastConsumed + 1);
}

/// Builds the memory instruction + reference block used in translation
/// prompts. Returns `(instruction, referenceBlock)`; [referenceBlock] is
/// empty when there is nothing to include.
(String instruction, String referenceBlock) memoryBlock({
  String notes = '',
  List<TranslatedPair> previous = const [],
}) {
  final note = notes.trim();
  final notePart = note.isEmpty
      ? ''
      : (note.length > notesLimit ? note.substring(0, notesLimit) : note);

  final buf = StringBuffer();
  if (notePart.isNotEmpty) {
    buf.writeln(
      'Overall context about this book (terminology, tone, characters, '
      'settings) follows. Use it to keep names and terms consistent. '
      'Do NOT translate it; it is background only:',
    );
    buf.writeln(notePart);
    buf.writeln();
  }
  if (previous.isNotEmpty) {
    buf.writeln(
      'Already translated paragraphs of this book follow as source=>target '
      'pairs. Match their terminology, register and style. '
      'Do NOT translate them again:',
    );
    for (final p in previous) {
      buf.writeln('---');
      buf.writeln(p.source);
      buf.writeln('=>');
      buf.writeln(p.translation);
    }
    buf.writeln();
  }
  if (buf.length == 0) return ('', '');
  final instruction =
      'Consistency context is provided below. Reuse established translations '
      'for recurring names and terms.';
  return (instruction, buf.toString());
}

/// Picks representative opening excerpts from chapter texts for the notes
/// draft prompt. Takes the first half of chapters plus evenly spread others,
/// skipping very short chapters.
List<String> notesExcerpts(
  List<List<String>> chapterTexts, {
  int chapters = 6,
  int perChapter = 1500,
}) {
  if (chapterTexts.isEmpty) return const [];
  String joinText(List<String> paragraphs, int limit) {
    final buf = StringBuffer();
    for (final p in paragraphs) {
      if (buf.length >= limit) break;
      buf.writeln(p);
    }
    final s = buf.toString().trim();
    return s.length > limit ? s.substring(0, limit) : s;
  }

  final long = <int>[];
  for (var i = 0; i < chapterTexts.length; i++) {
    final text = chapterTexts[i].join('\n');
    if (text.trim().length >= 400) long.add(i);
  }
  final pool = long.isEmpty
      ? [for (var i = 0; i < chapterTexts.length; i++) i]
      : long;

  final picked = <int>{};
  final headCount = (chapters / 2).ceil();
  for (var k = 0; k < headCount && k < pool.length; k++) {
    picked.add(pool[k]);
  }
  final rest = pool.sublist(headCount.clamp(0, pool.length));
  if (rest.isNotEmpty) {
    final take = chapters - picked.length;
    for (var k = 0; k < take; k++) {
      final pos = (k * rest.length) ~/ take;
      picked.add(rest[pos]);
    }
  }
  final ordered = pool.where(picked.contains).toList();
  return [for (final i in ordered) joinText(chapterTexts[i], perChapter)];
}

/// System/user prompt for drafting AI book notes.
/// Fiction (default) focuses on narration, characters and address forms;
/// [knowledge] (non-fiction) focuses on subject, readers, people/works and
/// conventions.
String notesDraftPrompt({
  required String title,
  String sourceLang = '',
  String targetLang = '',
  required List<String> excerpts,
  bool knowledge = false,
}) {
  final blocks = StringBuffer();
  for (var i = 0; i < excerpts.length; i++) {
    blocks.writeln('Excerpt ${i + 1}:');
    blocks.writeln(excerpts[i]);
    blocks.writeln();
  }
  final from = sourceLang.isEmpty ? 'the source language' : sourceLang;
  final to = targetLang.isEmpty ? 'the target language' : targetLang;
  final sections = knowledge
      ? '''
- SUBJECT: what the book is about, its field and scope.
- READERS AND VOICE: expected reader background and the register of the text.
- PEOPLE AND WORKS: key people, institutions and works; keep original names when appropriate.
- CONVENTIONS: numbering, citation, terminology and formatting habits the translation should follow.'''
      : '''
- NARRATION: point of view, tense and overall tone.
- PEOPLE: main characters/places; their established translations if any.
- ADDRESS: whether the translation should use formal or familiar address forms, and any honorific habits.''';
  return '''
You are helping a reader of the book "$title" (originally in $from, being
translated into $to). Based on the excerpts below, write a short set of
context notes to help a translator stay consistent.

Include only what the excerpts support:
$sections

Rules:
- Plain lines, no Markdown.
- One short line per point; skip sections that do not apply.
- At most 1,200 characters.
- Write the notes in English.

$blocks''';
}

/// Cleans an LLM notes reply: strips think-blocks, code fences, stray
/// markdown, and cuts to [notesLimit] at a line boundary.
String cleanNotesDraft(String reply, {int limit = notesLimit}) {
  var s = reply;
  // Strip <think>…</think> blocks.
  final thinkOpen = s.indexOf('<think>');
  if (thinkOpen >= 0) {
    final thinkClose = s.indexOf('</think>', thinkOpen);
    if (thinkClose >= 0) {
      s = s.substring(thinkClose + 8) + s.substring(0, thinkOpen);
    } else {
      s = s.substring(0, thinkOpen);
    }
  }
  // Strip code fences.
  s = s.replaceAll(RegExp(r'```[a-zA-Z]*\n?'), '');
  // Strip markdown emphasis/headers.
  s = s.replaceAll('**', '');
  final lines = const LineSplitter().convert(s);
  final cleaned = <String>[];
  for (var line in lines) {
    line = line.trim();
    while (line.startsWith('*') ||
        line.startsWith('#') ||
        line.startsWith('>')) {
      line = line.substring(1).trim();
    }
    if (line.isEmpty) {
      if (cleaned.isNotEmpty && cleaned.last.isNotEmpty) cleaned.add('');
      continue;
    }
    cleaned.add(line);
  }
  var out = cleaned.join('\n').trim();
  if (out.length > limit) {
    var cut = out.lastIndexOf('\n', limit);
    if (cut <= limit ~/ 2) cut = limit;
    out = out.substring(0, cut).trimRight();
  }
  return out;
}
