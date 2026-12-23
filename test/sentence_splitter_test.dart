import 'package:flutter_test/flutter_test.dart';
import 'package:poploli_reader/services/sentence_splitter.dart';

void main() {
  test('splits at sentence ends', () {
    expect(splitSentences('The door was open. Was anyone there? She waited there…'), [
      'The door was open.',
      'Was anyone there?',
      'She waited there…',
    ]);
  });

  test('keeps abbreviations, initials and numbers whole', () {
    expect(splitSentences('Mr. J. Smith paid 3.14 dollars to Dr. Brown. He then left.'), [
      'Mr. J. Smith paid 3.14 dollars to Dr. Brown.',
      'He then left.',
    ]);
  });

  test('keeps a quote with its speaker', () {
    expect(splitSentences('“Are you sure?” he asked. “Yes, I am sure.” She only smiled.'), [
      '“Are you sure?” he asked.',
      '“Yes, I am sure.”',
      'She only smiled.',
    ]);
  });

  test('joins very short pieces to a neighbour', () {
    expect(splitSentences('Oh! No. The lamp went out.'), [
      'Oh! No. The lamp went out.',
    ]);
    expect(splitSentences('The lamp went out. Oh!'), ['The lamp went out. Oh!']);
    expect(splitSentences('No.'), ['No.']);
  });

  test('splits Burmese and Japanese, which need no space', () {
    expect(splitSentences('သူ အိမ်ပြန်သွားသည်။မိုးရွာနေသည်။ လမ်းများ စိုနေသည်။'), [
      'သူ အိမ်ပြန်သွားသည်။',
      'မိုးရွာနေသည်။',
      'လမ်းများ စိုနေသည်။',
    ]);
    expect(splitSentences('彼は静かに家へ帰って行った。外では雨が降り続いていた。'), hasLength(2));
  });

  test('cuts an endless sentence without losing text or breaking a token', () {
    final words = List.generate(300, (i) => 'word$i').join(' ');
    final pieces = splitSentences(words);
    expect(pieces.every((p) => p.length <= maxSentenceChars), isTrue);
    expect(pieces.join(' '), words);

    final solid = '${'a' * (maxSentenceChars - 2)}{g12}${'b' * 50}';
    final cut = splitSentences(solid);
    expect(cut.join(), solid);
    expect(cut.where((p) => p.contains('{g12}')), hasLength(1));
  });

  test('blank text has no sentences', () => expect(splitSentences('  \n '), isEmpty));

  test('a line break separates a heading from its text', () {
    expect(splitSentences('Preface\nThis book has been a journey.'), [
      'Preface',
      'This book has been a journey.',
    ]);
  });
}
