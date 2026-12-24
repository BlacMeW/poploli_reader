import 'package:flutter_test/flutter_test.dart';
import 'package:poploli_reader/services/translation_validators.dart';

void main() {
  group('inconsistentTermParagraphs', () {
    test('consistent renderings across paragraphs are not flagged', () {
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'Alice went to the market.', output: 'Alice went to the market.'),
        (index: 1, source: 'Alice loved the market.', output: 'Alice loved the market.'),
        (index: 2, source: 'The market was busy for Alice.', output: 'The market was busy for Alice.'),
      ]);
      expect(flagged, isEmpty);
    });

    test('minority rendering is flagged, majority is not', () {
      // Each source's capitalized run ("Home was Alice") is echoed verbatim
      // except at index 0, where the name is rendered in Burmese instead.
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'Home was Alice.', output: 'Home was এলিস.'),
        (index: 1, source: 'Home was Alice.', output: 'Home was Alice.'),
        (index: 2, source: 'Home was Alice.', output: 'Home was Alice.'),
      ]);
      expect(flagged, {0});
    });

    test('majority rendering wins even when it appears second', () {
      // The Burmese rendering appears twice (indices 0, 1), the Latin one
      // once (index 2). The minority rendering loses, so index 2 is flagged.
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'It was Alice.', output: 'It was এলিস.'),
        (index: 1, source: 'It was Alice.', output: 'It was এলিস.'),
        (index: 2, source: 'It was Alice.', output: 'It was Alice.'),
      ]);
      expect(flagged, {2});
    });

    test('term in a single paragraph is never flagged', () {
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'Alice walked.', output: 'এলিস walked.'),
        (index: 1, source: 'The sun rose.', output: 'The sun rose.'),
      ]);
      expect(flagged, isEmpty);
    });

    test('case-only variants are not flagged', () {
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'New York is big.', output: 'New York is big.'),
        (index: 1, source: 'New York never sleeps.', output: 'new york never sleeps.'),
      ]);
      expect(flagged, isEmpty);
    });

    test('whitespace-only variants are not flagged', () {
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'The Great Gatsby is classic.', output: 'The  Great Gatsby is classic.'),
        (index: 1, source: 'Great Gatsby won awards.', output: 'Great Gatsby won awards.'),
      ]);
      expect(flagged, isEmpty);
    });

    test('glossary tokens are removed from candidate terms', () {
      // "Berlin" lives inside a glossary mask in the source, so it must not
      // be treated as a candidate term even though the output mentions it.
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'She left {g0} yesterday.', output: 'She left Berlin yesterday.'),
        (index: 1, source: 'Berlin was cold.', output: 'বার্লিন was cold.'),
      ]);
      expect(flagged, isEmpty);
    });

    test('empty outputs are ignored', () {
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'Alice walked.', output: '   '),
        (index: 1, source: 'Alice ran.', output: 'Alice ran.'),
      ]);
      expect(flagged, isEmpty);
    });

    test('output without the source term is not compared', () {
      // Full translations into another script will not contain the Latin
      // source term; they must not be compared against each other.
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'Alice went to Paris.', output: 'she went to the city.'),
        (index: 1, source: 'Alice met Bob in Paris.', output: 'he met a friend.'),
      ]);
      expect(flagged, isEmpty);
    });

    test('tie on counts is resolved by earliest first appearance', () {
      // Each rendering of the run "It was the Thames" has one occurrence,
      // so the earliest (index 0) wins and index 1 is flagged.
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'It was the Thames.', output: 'It was the Thames.'),
        (index: 1, source: 'It was the Thames.', output: 'It was the泰म्स.'),
      ]);
      expect(flagged, {1});
    });

    test('pure numbers are not candidates', () {
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'It is 1922.', output: 'It is 1922.'),
        (index: 1, source: 'It is nineteen.', output: 'It is 1922.'),
      ]);
      expect(flagged, isEmpty);
    });

    test('multi-word terms flag only the odd paragraph', () {
      // "Charles Dickens wrote" is one capitalized run echoed verbatim in
      // paragraphs 0 and 1; paragraph 2 renders a different name instead.
      final flagged = inconsistentTermParagraphs(pairs: [
        (index: 0, source: 'Charles Dickens wrote.', output: 'Charles Dickens wrote.'),
        (index: 1, source: 'Charles Dickens wrote.', output: 'Charles Dickens wrote.'),
        (index: 2, source: 'Charles Dickens wrote.', output: 'Charles Dickence wrote.'),
      ]);
      expect(flagged, {2});
    });
  });

  group('numbersMatch', () {
    test('identical numbers match', () {
      expect(numbersMatch('The price is 12 dollars.', 'The price is 12 dollars.'), isTrue);
    });

    test('changed number is a mismatch', () {
      expect(numbersMatch('The price is 12 dollars.', 'The price is 2 dollars.'), isFalse);
    });

    test('dropped number is a mismatch', () {
      expect(numbersMatch('It cost 12 dollars.', 'It cost dollars.'), isFalse);
    });

    test('reordered numbers still match (multiset comparison)', () {
      // Word order varies across languages, so only the counts per number
      // matter, not where they appear.
      expect(numbersMatch('A 1 B 2', 'B 2 A 1'), isTrue);
    });

    test('repeated numbers are counted per occurrence', () {
      expect(numbersMatch('2 and 2', '2 and 3'), isFalse);
      expect(numbersMatch('2 and 2', '2 later 2'), isTrue);
    });

    test('glossary mask digits do not cause a mismatch', () {
      // {g0}/{g1} masks contain digits that change when glossary entries
      // are applied; they are stripped before counting.
      expect(numbersMatch('She left {g0} with {g1}.', 'She left {g1} with {g0}.'), isTrue);
    });

    test('ISBN and URL digits are excluded', () {
      expect(
        numbersMatch('ISBN: 978-0-306-40615-7 see https://example.com/x', 'See the book.'),
        isTrue,
      );
    });

    test('source without numbers always matches', () {
      expect(numbersMatch('No digits here at all.', 'No digits here at all.'), isTrue);
      expect(numbersMatch('No digits here at all.', 'Output with 7.'), isTrue);
    });

    test('digit grouping is a formatting difference, not a mismatch', () {
      expect(
        numbersMatch('The total is 1,000 dollars.', 'The total is 1000 dollars.'),
        isTrue,
      );
      expect(numbersMatch('12,345,678 items', '12345678 items'), isTrue);
    });

    test('fullwidth digits match ASCII digits', () {
      expect(numbersMatch('Built in １９７０.', 'Built in 1970.'), isTrue);
    });

    test('spelled-out numbers fold to digits', () {
      expect(numbersMatch('He spent 1,000 dollars.', 'He spent one thousand dollars.'), isTrue);
      expect(numbersMatch('Page 21 has the map.', 'Page twenty-one has the map.'), isTrue);
      expect(
        numbersMatch('We had 1234 people.', 'We had one thousand two hundred thirty-four people.'),
        isTrue,
      );
    });

    test('normalization still catches real number changes', () {
      expect(numbersMatch('The total is 1,000 dollars.', 'The total is 100 dollars.'), isFalse);
      expect(numbersMatch('He spent 1,000 dollars.', 'He spent two thousand dollars.'), isFalse);
    });
  });

  group('validate', () {
    test('blank output is reported as empty', () {
      expect(validate(source: 'Any text here.', output: '   '), [Issue.empty]);
    });

    test('number mismatch is flagged', () {
      // Same-language pair with modest rewording so the untranslated and
      // tooShort checks stay quiet; only the digits differ.
      final issues = validate(
        source: 'The tower was completed in the year 1308 after three years of work.',
        output: 'The tower was finished in 1208 after four years of labour.',
      );
      expect(issues, contains(Issue.numberMismatch));
    });

    test('matching numbers are not flagged', () {
      final issues = validate(
        source: 'The tower was completed in the year 1308 after three years of work.',
        output: 'The tower was completed in 1308 after three years of work.',
      );
      expect(issues, isNot(contains(Issue.numberMismatch)));
    });

    test('duplicated sentences are flagged', () {
      final issues = validate(
        source:
            'Heavy rain filled the gutters overnight. The wind bent the old trees along the river road. Summer ended early that year and people lit their fires.',
        output:
            'Heavy rain filled the gutters overnight. The wind bent the old trees along the river road. Summer ended early that year and people lit their fires. Heavy rain filled the gutters overnight. The wind bent the old trees along the river road. Summer ended early and the people lit fires again.',
      );
      expect(issues, contains(Issue.sentenceCountMismatch));
    });
  });

  group('sentenceCountsMatch', () {
    test('similar sentence counts match', () {
      expect(
        sentenceCountsMatch(
          'The tower was completed in the year 1308. It took three years of work. Many workers died during the construction.',
          'The tower was finished in 1308. It took three years of labour. Many workers died during the build.',
        ),
        isTrue,
      );
    });

    test('pure drops are left to isTooShort', () {
      // A long source of four sentences with only the first kept: the helper
      // stays out of it because isTooShort already reports that defect.
      expect(
        sentenceCountsMatch(
          'The tower rose for three long years while the workers hauled heavy stone up the scaffolding every summer. The old scaffolding creaked loudly whenever the autumn winds arrived. The master mason checked every joint before the plasterers came. It stood complete and shining in the year 1308.',
          'The tower rose for three long years while the workers hauled heavy stone up the scaffolding every summer.',
        ),
        isTrue,
      );
    });

    test('duplication is a mismatch', () {
      expect(
        sentenceCountsMatch(
          'Heavy rain filled the gutters overnight. The wind bent the old trees along the river road. Summer ended early that year and people lit their fires.',
          'Heavy rain filled the gutters overnight. The wind bent the old trees along the river road. Summer ended early that year and people lit their fires. Heavy rain filled the gutters overnight. The wind bent the old trees along the river road. Summer ended early and the people lit fires again.',
        ),
        isFalse,
      );
    });

    test('sources with few real sentences are skipped', () {
      expect(sentenceCountsMatch('One short sentence.', 'Five. Four. Three. Two. One.'), isTrue);
    });

    test('abbreviation-heavy sources are not miscounted', () {
      // "J. C." style initials must not inflate the source sentence count.
      expect(
        sentenceCountsMatch(
          'J. C. wrote the book. It was published in 1922. Later he revised it twice.',
          'J. C. ရေးသားထားသော စာအုပ်ဖြစ်သည်။ ၁၉၂၂ ခုနှစ်တွင် ထုတ်ဝေခဲ့သည်။',
        ),
        isTrue,
      );
    });

    test('mild divergence in both directions still matches', () {
      expect(
        sentenceCountsMatch(
          'Rain fell all night. The streets flooded. Ferries stopped running. Children stayed home. The water began to rise.',
          'Rain fell all night. The streets flooded. Ferries stopped.',
        ),
        isTrue,
      );
    });
  });
}
