/// The words of the original text that get a meaning in the book's index.
library;

/// Letters, with apostrophes or hyphens inside ("don't", "well-known").
final wordPattern = RegExp(
  r"[\p{L}\p{M}]+(?:['’\-][\p{L}\p{M}]+)*",
  unicode: true,
);

/// Too common to be worth a model request.
const _common = {
  'all',
  'and',
  'any',
  'are',
  'but',
  'can',
  'could',
  'did',
  'does',
  'for',
  'from',
  'had',
  'has',
  'have',
  'her',
  'him',
  'his',
  'how',
  'into',
  'its',
  'may',
  'not',
  'now',
  'one',
  'our',
  'out',
  'she',
  'should',
  'some',
  'than',
  'that',
  'the',
  'their',
  'them',
  'then',
  'there',
  'these',
  'they',
  'this',
  'those',
  'too',
  'very',
  'was',
  'were',
  'what',
  'when',
  'where',
  'which',
  'who',
  'why',
  'will',
  'with',
  'would',
  'you',
  'your',
};

/// The distinct words of [texts] worth indexing, lower-cased, in order.
Iterable<String> indexableWords(Iterable<String> texts) => {
  for (final text in texts)
    for (final match in wordPattern.allMatches(text))
      if (match[0]!.length > 2 && !_common.contains(match[0]!.toLowerCase()))
        match[0]!.toLowerCase(),
};
