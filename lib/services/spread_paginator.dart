/// The part of a paragraph on one page: its sentences [from] to [to]
/// (exclusive). [to] is null when the page has the rest of the paragraph.
typedef PageSlice = ({int paragraph, int from, int? to});

/// Height of the sentences [from] to [to] of a paragraph in a page column.
typedef SliceHeight = double Function(int paragraph, int from, int to);

/// Fills the pages of a single-page view: paragraphs are packed sequentially
/// up to [pageHeight], splitting across pages at sentence boundaries when a
/// paragraph does not fit.
List<List<PageSlice>> paginatePages(
  Map<int, int> sentenceCounts, {
  required SliceHeight heightOf,
  required double pageHeight,
}) {
  final all = [
    for (final e in sentenceCounts.entries) (e.key, 0, e.value, e.value),
  ];
  return _fill(all, heightOf, pageHeight);
}

/// Fills the pages of a two-page spread view: the left page first, then the
/// right one, then the next spread, as in a printed book. A paragraph that
/// does not fit continues on the next page at a sentence.
///
/// [sentenceCounts] gives the paragraphs in reading order with the number of
/// pieces each may be split into (1 keeps it whole). Returns an even number
/// of pages: page 2n is the left and 2n+1 the right page of spread n.
List<List<PageSlice>> paginateSpreads(
  Map<int, int> sentenceCounts, {
  required SliceHeight heightOf,
  required double pageHeight,
}) {
  final all = [
    for (final e in sentenceCounts.entries) (e.key, 0, e.value, e.value),
  ];
  final pages = _fill(all, heightOf, pageHeight);
  if (pages.length.isEven) return pages;

  // The last spread has text for one page only: share it between the two
  // rather than leave the right page empty.
  final last = [
    for (final s in pages.removeLast())
      (
        s.paragraph,
        s.from,
        s.to ?? sentenceCounts[s.paragraph]!,
        sentenceCounts[s.paragraph]!,
      ),
  ];
  final total = last.fold(0.0, (sum, s) => sum + heightOf(s.$1, s.$2, s.$3));
  var shared = <List<PageSlice>>[];
  for (var part = 0.5; part <= 1; part += 0.05) {
    shared = _fill(last, heightOf, total * part);
    if (shared.length <= 2) break;
  }
  return pages
    ..addAll(shared)
    ..addAll([if (shared.length == 1) <PageSlice>[]]);
}

/// [parts] are (paragraph, from, to, sentences in the whole paragraph).
List<List<PageSlice>> _fill(
  List<(int, int, int, int)> parts,
  SliceHeight heightOf,
  double pageHeight,
) {
  final pages = <List<PageSlice>>[];
  var room = 0.0;
  void newPage() {
    pages.add([]);
    room = pageHeight;
  }

  for (final (paragraph, start, end, count) in parts) {
    var from = start;
    while (from < end) {
      if (pages.isEmpty) newPage();
      var to = from;
      while (to < end && heightOf(paragraph, from, to + 1) <= room) {
        to++;
      }
      if (to == from) {
        if (pages.last.isNotEmpty) {
          newPage();
          continue;
        }
        to++; // taller than a page: nothing to gain from another page
      }
      pages.last.add((
        paragraph: paragraph,
        from: from,
        to: to == count ? null : to,
      ));
      room -= heightOf(paragraph, from, to);
      from = to;
      if (from < end) newPage();
    }
  }
  return pages;
}
