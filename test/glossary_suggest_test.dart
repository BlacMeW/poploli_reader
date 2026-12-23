import 'package:flutter_test/flutter_test.dart';
import 'package:poploli_reader/services/glossary_suggest.dart';

typedef Pair = ({int index, String source, String output});

Pair p(int index, String source, String output) =>
    (index: index, source: source, output: output);

void main() {
  group('glossarySuggestions', () {
    test('extracts capitalized runs and counts paragraphs', () {
      final out = glossarySuggestions(pairs: [
        p(0, 'Alice walked through London.', 'A walked through L.'),
        p(1, 'Alice waited in London.', 'A waited in L.'),
      ]);
      expect(out.map((s) => s.source), containsAll(['Alice', 'London']));
      expect(out.firstWhere((s) => s.source == 'Alice').count, 2);
      expect(out.firstWhere((s) => s.source == 'London').count, 2);
    });

    test('keeps multi-word terms intact', () {
      final out = glossarySuggestions(pairs: [
        p(0, 'Oxford World\'s Classics publishes classics.', 'X'),
      ]);
      // "Oxford" plus the run up to 3 more words is allowed.
      expect(out.any((s) => s.source.startsWith('Oxford')), isTrue);
    });

    test('drops short single words and pure numbers', () {
      final out = glossarySuggestions(pairs: [
        p(0, 'A B C 42 2024 Dora explored.', 'X'),
      ]);
      final sources = out.map((s) => s.source).toList();
      expect(sources, isNot(contains('A')));
      expect(sources, isNot(contains('B')));
      expect(sources, isNot(contains('42')));
      expect(sources, isNot(contains('2024')));
      expect(sources, contains('Dora'));
    });

    test('skips existing sources case-insensitively', () {
      final out = glossarySuggestions(
        pairs: [
          p(0, 'Alice met BOB in Paris.', 'X'),
        ],
        existingSources: ['alice', ' Paris '],
      );
      final sources = out.map((s) => s.source).toList();
      expect(sources, isNot(contains('Alice')));
      expect(sources, isNot(contains('Paris')));
      expect(sources, contains('BOB'));
    });

    test('drops terms kept verbatim in every output', () {
      final out = glossarySuggestions(pairs: [
        p(0, 'Ubuntu is a distro.', 'Ubuntu ဆိုတာ distro ဖြစ်တယ်။'),
        p(1, 'I like Ubuntu.', 'Ubuntu က နှစ်သက်တယ်။'),
        p(2, 'Yuki came too.', 'Yuki လည်း လာပါတယ်။'),
        p(3, 'Zara left early.', 'Zara စောစွာ ထွက်သွားတယ်။'),
      ]);
      final sources = out.map((s) => s.source).toList();
      // Kept verbatim everywhere -> treated as already handled.
      expect(sources, isNot(contains('Ubuntu')));
      expect(sources, isNot(contains('Yuki')));
      expect(sources, isNot(contains('Zara')));
    });

    test('keeps a term when any output translates it', () {
      final out = glossarySuggestions(pairs: [
        p(0, 'Ubuntu is a distro.', 'Ubuntu ဆိုတာ ...'),
        p(1, 'I like Ubuntu.', 'ဥဏ်တူး က နှစ်သက်တယ်။'),
      ]);
      expect(out.map((s) => s.source), contains('Ubuntu'));
    });

    test('counts each term at most once per paragraph', () {
      final out = glossarySuggestions(pairs: [
        p(0, 'Alice and Alice and Alice.', 'X Y Z'),
      ]);
      expect(out.firstWhere((s) => s.source == 'Alice').count, 1);
    });

    test('skips paragraphs with empty translation', () {
      final out = glossarySuggestions(pairs: [
        p(0, 'Alice came.', '   '),
        p(1, 'Alice left.', 'A ထွက်သွားတယ်။'),
      ]);
      expect(out.length, 1);
      expect(out.single.source, 'Alice');
      expect(out.single.count, 1);
    });

    test('removes glossary tokens and addresses before extraction', () {
      final out = glossarySuggestions(pairs: [
        p(0, 'Met {g0} at https://example.com/Book and bob@site.org.',
            'X'),
      ]);
      final sources = out.map((s) => s.source).toList();
      expect(sources, isNot(contains('{g0}')));
      expect(sources.any((s) => s.contains('example.com')), isFalse);
      expect(sources.any((s) => s.contains('bob@site.org')), isFalse);
    });

    test('sorts by count desc, ties by first appearance', () {
      final out = glossarySuggestions(pairs: [
        p(0, 'Alpha started.', 'X'),
        p(1, 'Beta started.', 'Y'),
        p(2, 'Alpha again, and Beta again.', 'Z W'),
        p(3, 'Gamma joined.', 'V'),
      ]);
      final sources = out.map((s) => s.source).toList();
      // Alpha and Beta tie at count 2; Alpha appeared first. Gamma count 1.
      expect(sources.indexOf('Alpha'), lessThan(sources.indexOf('Beta')));
      expect(sources.last, 'Gamma');
    });

    test('caps results at limit', () {
      // 15 distinct capitalized terms (>= 3 chars), each in its own
      // paragraph, whose translations do not keep the term verbatim.
      const names = [
        'Ada Cole', 'Blake Fox', 'Cedar Pine', 'Dana Reed', 'Elm Shore',
        'Faye Wren', 'Gale Stone', 'Hope Marsh', 'Iris Vale', 'Jude Lane',
        'Kira Dawn', 'Lark Sky', 'Mira Rose', 'Nero Flint', 'Opal Rain',
      ];
      final pairs = [
        for (var i = 0; i < names.length; i++)
          p(i, '${names[i]} stood alone in this paragraph.', 'X Y Z'),
      ];
      final out = glossarySuggestions(pairs: pairs, limit: 5);
      expect(out.length, 5);
    });

    test('returns empty for empty input', () {
      expect(glossarySuggestions(pairs: []), isEmpty);
    });
  });
}
