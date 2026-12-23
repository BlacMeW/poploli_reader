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
}
