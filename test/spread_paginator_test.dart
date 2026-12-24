import 'package:flutter_test/flutter_test.dart';
import 'package:poploli_reader/services/spread_paginator.dart';

void main() {
  /// Paragraphs given as the heights of their sentences.
  List<List<PageSlice>> pages(List<List<double>> paragraphs) => paginateSpreads(
    {for (var i = 0; i < paragraphs.length; i++) i: paragraphs[i].length},
    heightOf: (p, from, to) =>
        paragraphs[p].sublist(from, to).fold(0, (a, b) => a + b),
    pageHeight: 100,
  );
  PageSlice slice(int p, [int from = 0, int? to]) =>
      (paragraph: p, from: from, to: to);

  test('fills left, then right, then the next spread', () {
    expect(pages([[60], [40], [50], [50], [70], [20], [90], [5]]), [
      [slice(0), slice(1)],
      [slice(2), slice(3)],
      [slice(4), slice(5)],
      [slice(6), slice(7)],
    ]);
  });

  test('a paragraph continues on the next page at a sentence', () {
    expect(pages([[60], [30, 30, 30]]), [
      [slice(0), slice(1, 0, 1)],
      [slice(1, 1)],
    ]);
  });

  test('shares a half-filled last spread between both pages', () {
    expect(pages([[20], [20], [20], [20]]), [
      [slice(0), slice(1)],
      [slice(2), slice(3)],
    ]);
    expect(pages([[20, 20, 20, 20]]), [
      [slice(0, 0, 2)],
      [slice(0, 2)],
    ]);
    expect(pages([[10], [80]]), [
      [slice(0)],
      [slice(1)],
    ]);
  });

  test('one sentence leaves the right page empty', () {
    expect(pages([[30]]), [
      [slice(0)],
      <PageSlice>[],
    ]);
    expect(pages([]), isEmpty);
  });

  test('a sentence taller than a page stands alone', () {
    expect(pages([[50], [300], [80], [90]]), [
      [slice(0)],
      [slice(1)],
      [slice(2)],
      [slice(3)],
    ]);
  });

  test('every sentence is on exactly one page', () {
    final text = [
      for (var p = 0; p < 40; p++)
        [for (var i = 0; i <= p % 7; i++) 10.0 + (p * 13 + i * 29) % 60],
    ];
    final seen = <(int, int)>[
      for (final page in pages(text))
        for (final s in page)
          for (var i = s.from; i < (s.to ?? text[s.paragraph].length); i++)
            (s.paragraph, i),
    ];
    expect(seen, [
      for (var p = 0; p < text.length; p++)
        for (var i = 0; i < text[p].length; i++) (p, i),
    ]);
  });

  group('paginatePages (single-page)', () {
    List<List<PageSlice>> singlePages(
      List<List<double>> paragraphs, {
      double pageHeight = 100,
    }) =>
        paginatePages(
          {for (var i = 0; i < paragraphs.length; i++) i: paragraphs[i].length},
          heightOf: (p, from, to) =>
              paragraphs[p].sublist(from, to).fold(0, (a, b) => a + b),
          pageHeight: pageHeight,
        );

    test('packs paragraphs up to pageHeight and moves overflow to next page', () {
      expect(singlePages([[60], [40], [50], [60]]), [
        [slice(0), slice(1)],
        [slice(2)],
        [slice(3)],
      ]);
    });

    test('splits a paragraph at sentence boundaries across pages', () {
      expect(singlePages([[60], [30, 30, 30]]), [
        [slice(0), slice(1, 0, 1)],
        [slice(1, 1)],
      ]);
    });

    test('reflows into fewer or more pages when pageHeight changes', () {
      final paras = [
        [40.0],
        [40.0],
        [40.0],
        [40.0],
      ];
      expect(singlePages(paras, pageHeight: 80).length, 2);
      expect(singlePages(paras, pageHeight: 160).length, 1);
      expect(singlePages(paras, pageHeight: 40).length, 4);
    });
  });
}
