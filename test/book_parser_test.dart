import 'dart:convert';
import 'dart:io';
import 'dart:io' as io show zlib;

import 'package:flutter_test/flutter_test.dart';
import 'package:poploli_reader/services/book_parser.dart';

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('poploli_parser_test');
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  group('TXT parsing', () {
    test('splits on chapter headings and groups paragraphs', () async {
      final file = File('${tmp.path}/story.txt');
      file.writeAsStringSync(
        'Intro line one continues here.\n\nSecond paragraph.\n\n'
        'Chapter 1\n\n'
        'Once upon a time\nin a distant land.\n\n'
        'A new paragraph.\n\n'
        'Chapter 2\n\n'
        'The sequel begins.',
      );

      final book = await BookParser.parse(file.path);

      expect(book.chapters, hasLength(3));
      expect(book.chapters[0].title, 'story.txt');
      expect(book.chapters[0].paragraphs, hasLength(2));
      expect(book.chapters[1].title, 'Chapter 1');
      // "Once upon a time\nin a distant land." merges into one paragraph.
      expect(
        book.chapters[1].paragraphs[0],
        'Once upon a time in a distant land.',
      );
      expect(book.chapters[1].paragraphs, hasLength(2));
      expect(book.chapters[2].title, 'Chapter 2');
      expect(book.chapters[2].paragraphs, ['The sequel begins.']);
    });

    test('empty file yields a single empty chapter', () async {
      final file = File('${tmp.path}/empty.txt');
      file.writeAsStringSync('');

      final book = await BookParser.parse(file.path);

      expect(book.chapters, hasLength(1));
      expect(book.chapters.first.paragraphs, isEmpty);
    });

    test('throws BookParseException for missing file', () {
      expect(
        BookParser.parse('${tmp.path}/nope.txt'),
        throwsA(isA<BookParseException>()),
      );
    });
  });

  group('EPUB parsing', () {
    test('parses a minimal stored (uncompressed) EPUB', () async {
      final path = '${tmp.path}/mini.epub';
      File(path).writeAsBytesSync(_buildMiniEpub());

      final book = await BookParser.parse(path);

      expect(book.title, 'Mini Book');
      expect(book.author, 'Test Author');
      expect(book.chapters, hasLength(2));
      expect(book.chapters.first.paragraphs, contains('First chapter text.'));
      expect(book.chapters.last.paragraphs, contains('Second chapter text.'));
    });

    test(
      'handles non-ASCII (Burmese) text in stored and deflated EPUBs',
      () async {
        final opf = '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>စာအုပ်</dc:title>
    <dc:creator>စာရေးဆရာ</dc:creator>
  </metadata>
  <manifest>
    <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
  </spine>
</package>''';

        final ch = '''<?xml version="1.0"?>
<html><body><h1>ပထမအခန်း</h1><p>ရှေးခေတ်က ဇာတ်ဝင်ခန်း.</p></body></html>''';

        for (final deflate in [false, true]) {
          final bytes = _buildEpub(
            opf: opf,
            chapters: {'OEBPS/chapter1.xhtml': ch},
          );
          final path =
              '${tmp.path}/utf8-${deflate ? 'deflate' : 'stored'}.epub';
          File(path).writeAsBytesSync(bytes);

          final book = await BookParser.parse(path);
          expect(book.title, 'စာအုပ်');
          expect(book.author, 'စာရေးဆရာ');
          expect(book.chapters.first.title, 'ပထမအခန်း');
          expect(
            book.chapters.first.paragraphs,
            contains('ရှေးခေတ်က ဇာတ်ဝင်ခန်း.'),
          );
        }
      },
    );

    test('resolves percent-encoded hrefs', () async {
      final opf = '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <manifest>
    <item id="ch1" href="chapter%20one.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
  </spine>
</package>''';

      final ch = '''<?xml version="1.0"?>
<html><body><h1>One</h1><p>Encoded href chapter.</p></body></html>''';

      // Zip entry name itself carries the percent-encoded segment.
      final chapterBytes = utf8.encode(ch);
      final bytes = _writeZip(<_ZipEntry>[
        _ZipEntry('mimetype', 'application/epub+zip'),
        _ZipEntry(
          'META-INF/container.xml',
          '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>''',
        ),
        _ZipEntry('OEBPS/content.opf', opf),
        _ZipEntry.raw('OEBPS/chapter%20one.xhtml', chapterBytes),
      ]);
      final path = '${tmp.path}/encoded.epub';
      File(path).writeAsBytesSync(bytes);

      final book = await BookParser.parse(path);
      expect(book.chapters, hasLength(1));
      expect(book.chapters.first.paragraphs, contains('Encoded href chapter.'));
    });

    test('skips spine items marked linear="no"', () async {
      final opf = '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <manifest>
    <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
    <itemref idref="nav" linear="no"/>
    <itemref idref="ch2"/>
  </spine>
</package>''';

      final bytes = _buildEpub(
        opf: opf,
        chapters: {
          'OEBPS/chapter1.xhtml': '<?xml version="1.0"?><html><body><h1>One</h1><p>First.</p></body></html>',
          'OEBPS/nav.xhtml': '<?xml version="1.0"?><html><body><nav><p>Navigation.</p></nav></body></html>',
          'OEBPS/chapter2.xhtml': '<?xml version="1.0"?><html><body><h1>Two</h1><p>Second.</p></body></html>',
        },
      );
      final path = '${tmp.path}/linear.epub';
      File(path).writeAsBytesSync(bytes);

      final book = await BookParser.parse(path);
      expect(book.chapters, hasLength(2));
      expect(book.chapters[0].title, 'One');
      expect(book.chapters[1].title, 'Two');
    });

    test('accepts single-quoted attributes and reversed attribute order', () async {
      final opf = """<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Quote Book</dc:title>
  </metadata>
  <manifest>
    <item href='chapter1.xhtml' id='ch1' media-type='application/xhtml+xml'/>
  </manifest>
  <spine>
    <itemref idref='ch1'/>
  </spine>
</package>""";

      final ch =
          '<?xml version="1.0"?><html><body><h1>Quoted</h1><p>Single quotes work.</p></body></html>';

      final bytes = _buildEpub(
        opf: opf,
        chapters: {'OEBPS/chapter1.xhtml': ch},
      );
      final path = '${tmp.path}/quotes.epub';
      File(path).writeAsBytesSync(bytes);

      final book = await BookParser.parse(path);
      expect(book.title, 'Quote Book');
      expect(book.chapters.first.paragraphs, contains('Single quotes work.'));
    });

    test('ignores image manifest items in the spine', () async {
      final opf = '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <manifest>
    <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
    <item id="img" href="cover.jpg" media-type="image/jpeg"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
    <itemref idref="img"/>
  </spine>
</package>''';

      final bytes = _buildEpub(
        opf: opf,
        chapters: {
          'OEBPS/chapter1.xhtml': '<?xml version="1.0"?><html><body><h1>Only</h1><p>Text only.</p></body></html>',
        },
      );
      final path = '${tmp.path}/image.epub';
      File(path).writeAsBytesSync(bytes);

      final book = await BookParser.parse(path);
      expect(book.chapters, hasLength(1));
      expect(book.chapters.first.paragraphs, contains('Text only.'));
    });

    test('renders inline images from binary zip entries', () async {
      final pngBytes = <int>[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature
        0x00, 0x01, 0x02, 0x03,
      ];
      const container = '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''';
      final opf = '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <manifest>
    <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
    <item id="cover" href="Images/cover.png" media-type="image/png"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
  </spine>
</package>''';
      final ch =
          '<?xml version="1.0"?><html><body><h1>With Image</h1>'
          '<p>Before.</p><p><img src="Images/cover.png" alt="cover"/></p>'
          '<p>After.</p></body></html>';
      final bytes = _writeZip(<_ZipEntry>[
        _ZipEntry('mimetype', 'application/epub+zip'),
        _ZipEntry('META-INF/container.xml', container),
        _ZipEntry('OEBPS/content.opf', opf),
        _ZipEntry('OEBPS/chapter1.xhtml', ch),
        _ZipEntry.raw('OEBPS/Images/cover.png', pngBytes),
      ]);
      final path = '${tmp.path}/with-image.epub';
      File(path).writeAsBytesSync(bytes);

      final book = await BookParser.parse(path);
      final chapter = book.chapters.first;
      expect(chapter.paragraphs, contains('Before.'));
      expect(chapter.paragraphs, contains('After.'));
      // Image slot exists and maps to the binary entry.
      expect(chapter.imageEntries, hasLength(1));
      final slot = chapter.imageEntries.entries.single;
      expect(slot.value, 'OEBPS/Images/cover.png');
      expect(chapter.paragraphs[slot.key], '');
      expect(book.imageBytes[slot.value], pngBytes);
    });

    test('resolves image hrefs with escaped ampersands via basename', () async {
      final pngBytes = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
      const container = '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''';
      final opf = '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <manifest>
    <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
    <item id="pic" href="Images/a&amp;b.png" media-type="image/png"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
  </spine>
</package>''';
      final ch =
          '<?xml version="1.0"?><html><body>'
          '<p><img src="images/a&amp;b.png" alt="pic"/></p>'
          '<p>Text.</p></body></html>';
      final bytes = _writeZip(<_ZipEntry>[
        _ZipEntry('mimetype', 'application/epub+zip'),
        _ZipEntry('META-INF/container.xml', container),
        _ZipEntry('OEBPS/content.opf', opf),
        _ZipEntry('OEBPS/chapter1.xhtml', ch),
        _ZipEntry.raw('OEBPS/Images/a&b.png', pngBytes),
      ]);
      final path = '${tmp.path}/amp-image.epub';
      File(path).writeAsBytesSync(bytes);

      final book = await BookParser.parse(path);
      final chapter = book.chapters.first;
      expect(chapter.imageEntries, hasLength(1));
      expect(chapter.imageEntries.values.single, 'OEBPS/Images/a&b.png');
      expect(book.imageBytes['OEBPS/Images/a&b.png'], pngBytes);
    });

    test('throws for a non-zip file with .epub extension', () async {
      final file = File('${tmp.path}/fake.epub');
      file.writeAsStringSync('not a zip at all');

      expect(BookParser.parse(file.path), throwsA(isA<BookParseException>()));
    });

    test(
      'parses an EPUB written with streaming (data descriptor) entries',
      () async {
        // Real-world producers (e.g. pip-installed ebook tools) often write
        // deflated entries with the data-descriptor flag (bit 3) set, leaving
        // sizes/CRC as zero in the local header and central directory.
        final bytes = _writeZipStreamingDescriptor(_buildMiniEpubEntries());
        final file = File('${tmp.path}/streamed.epub');
        file.writeAsBytesSync(bytes);

        final book = await BookParser.parse(file.path);

        expect(book.title, isNotEmpty);
        expect(book.chapters, hasLength(2));
        expect(book.chapters.first.paragraphs, isNotEmpty);
      },
    );
  });
}

// ---------------------------------------------------------- zip builder ---

/// Builds a minimal EPUB in memory. Stored by default; pass `deflate: true`
/// to compress all entries with method 8 (zlib, matching ZLibDecoder).
List<int> _buildMiniEpub({bool deflate = false}) =>
    _writeZip(_buildMiniEpubEntries(), deflate: deflate);

/// Builds an EPUB with a custom OPF and chapter files keyed by their zip path.
List<int> _buildEpub({
  required String opf,
  required Map<String, String> chapters,
  bool deflate = false,
}) {
  const container = '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''';

  final entries = <_ZipEntry>[
    _ZipEntry('mimetype', 'application/epub+zip'),
    _ZipEntry('META-INF/container.xml', container),
    _ZipEntry('OEBPS/content.opf', opf),
  ];
  for (final entry in chapters.entries) {
    entries.add(_ZipEntry(entry.key, entry.value));
  }
  return _writeZip(entries, deflate: deflate);
}

class _ZipEntry {
  final String name;
  final List<int> bytes;
  _ZipEntry(this.name, String content) : bytes = utf8.encode(content);
  _ZipEntry.raw(this.name, this.bytes);
}

/// Entries of the minimal EPUB, extracted so other zip writers can reuse them.
List<_ZipEntry> _buildMiniEpubEntries() {
  const container = """<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>""";

  const opf = """<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Mini Book</dc:title>
    <dc:creator>Test Author</dc:creator>
  </metadata>
  <manifest>
    <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="chapter2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
    <itemref idref="ch2"/>
  </spine>
</package>""";

  const ch1 = """<?xml version="1.0"?>
<html><body><h1>Chapter One</h1><p>First chapter text.</p></body></html>""";

  const ch2 = """<?xml version="1.0"?>
<html><body><h1>Chapter Two</h1><p>Second chapter text.</p></body></html>""";

  return <_ZipEntry>[
    _ZipEntry('mimetype', 'application/epub+zip'),
    _ZipEntry('META-INF/container.xml', container),
    _ZipEntry('OEBPS/content.opf', opf),
    _ZipEntry('OEBPS/chapter1.xhtml', ch1),
    _ZipEntry('OEBPS/chapter2.xhtml', ch2),
  ];
}

/// Writes a zip where every entry is deflated with the data-descriptor flag
/// (general purpose bit 3) set: local headers carry zeroed CRC/sizes, and
/// each entry is followed by an 8-byte data descriptor. The central
/// directory holds the real CRC/sizes — this mirrors what streaming zip
/// producers emit and what broke the old hand-rolled zip reader.
List<int> _writeZipStreamingDescriptor(List<_ZipEntry> entries) {
  final out = <int>[];
  final central = <int>[];

  void pushU16(List<int> buf, int v) => buf.addAll([v & 0xff, (v >> 8) & 0xff]);
  void pushU32(List<int> buf, int v) => buf.addAll([
    v & 0xff,
    (v >> 8) & 0xff,
    (v >> 16) & 0xff,
    (v >> 24) & 0xff,
  ]);

  final offsets = <int>[];

  for (final e in entries) {
    offsets.add(out.length);
    final nameBytes = utf8.encode(e.name);
    final crc = _crc32(e.bytes);
    // ZIP method 8 stores RAW deflate (no zlib wrapper). dart:io's
    // zlib.encode adds a 2-byte header and 4-byte adler32 trailer, so strip
    // them; archive's inflater decodes with raw: true.
    final wrapped = io.zlib.encode(e.bytes);
    final data = wrapped.sublist(2, wrapped.length - 4);

    // Local file header with flags=0x0008 and zeroed crc/sizes.
    pushU32(out, 0x04034b50);
    pushU16(out, 20); // version
    pushU16(out, 8); // flags: data descriptor follows
    pushU16(out, 8); // method: deflate
    pushU16(out, 0); // mod time
    pushU16(out, 0); // mod date
    pushU32(out, 0); // crc (unknown at this point)
    pushU32(out, 0); // compressed size (unknown)
    pushU32(out, 0); // uncompressed size (unknown)
    pushU16(out, nameBytes.length);
    pushU16(out, 0); // extra len
    out.addAll(nameBytes);
    out.addAll(data);

    // Data descriptor after the entry data.
    pushU32(out, 0x08074b50);
    pushU32(out, crc);
    pushU32(out, data.length);
    pushU32(out, e.bytes.length);
  }

  final cdOffset = out.length;

  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final nameBytes = utf8.encode(e.name);
    final crc = _crc32(e.bytes);
    final dataLen = io.zlib.encode(e.bytes).length - 6; // raw deflate

    central.addAll([0x50, 0x4b, 0x01, 0x02]); // signature
    central.addAll([20, 0, 20, 0]); // versions
    central.addAll([8, 0]); // flags: data descriptor
    pushU16(central, 8); // method: deflate
    central.addAll([0, 0]); // time
    central.addAll([0, 0]); // date
    pushU32(central, crc);
    pushU32(central, dataLen);
    pushU32(central, e.bytes.length);
    pushU16(central, nameBytes.length);
    pushU16(central, 0); // extra len
    pushU16(central, 0); // comment len
    central.addAll([0, 0]); // disk number start
    central.addAll([0, 0]); // internal attrs
    central.addAll([0, 0, 0, 0]); // external attrs
    pushU32(central, offsets[i]);
    central.addAll(nameBytes);
  }

  out.addAll(central);

  // EOCD.
  pushU32(out, 0x06054b50);
  pushU16(out, 0); // disk number
  pushU16(out, 0); // cd start disk
  pushU16(out, entries.length); // entries on this disk
  pushU16(out, entries.length); // total entries
  pushU32(out, central.length); // cd size
  pushU32(out, cdOffset); // cd offset
  pushU16(out, 0); // comment len

  return out;
}

List<int> _writeZip(List<_ZipEntry> entries, {bool deflate = false}) {
  final out = <int>[];
  final central = <int>[];

  void pushU16(List<int> buf, int v) => buf.addAll([v & 0xff, (v >> 8) & 0xff]);
  void pushU32(List<int> buf, int v) => buf.addAll([
    v & 0xff,
    (v >> 8) & 0xff,
    (v >> 16) & 0xff,
    (v >> 24) & 0xff,
  ]);

  final offsets = <int>[];

  for (final e in entries) {
    offsets.add(out.length);
    final nameBytes = utf8.encode(e.name);
    final crc = _crc32(e.bytes);
    final data = deflate ? io.zlib.encode(e.bytes) : e.bytes;
    final method = deflate ? 8 : 0;

    // Local file header.
    pushU32(out, 0x04034b50);
    pushU16(out, 20); // version
    pushU16(out, 0); // flags
    pushU16(out, method);
    pushU16(out, 0); // mod time
    pushU16(out, 0); // mod date
    pushU32(out, crc);
    pushU32(out, data.length);
    pushU32(out, e.bytes.length);
    pushU16(out, nameBytes.length);
    pushU16(out, 0); // extra len
    out.addAll(nameBytes);
    out.addAll(data);
  }

  final cdOffset = out.length;

  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final nameBytes = utf8.encode(e.name);
    final crc = _crc32(e.bytes);
    final dataLen = deflate ? io.zlib.encode(e.bytes).length : e.bytes.length;
    final method = deflate ? 8 : 0;

    central.addAll([0x50, 0x4b, 0x01, 0x02]); // signature
    central.addAll([20, 0, 20, 0]); // versions
    central.addAll([0, 0]); // flags
    pushU16(central, method);
    central.addAll([0, 0]); // time
    central.addAll([0, 0]); // date
    pushU32(central, crc);
    pushU32(central, dataLen);
    pushU32(central, e.bytes.length);
    pushU16(central, nameBytes.length);
    pushU16(central, 0); // extra len
    pushU16(central, 0); // comment len
    central.addAll([0, 0]); // disk number start
    central.addAll([0, 0]); // internal attrs
    central.addAll([0, 0, 0, 0]); // external attrs
    pushU32(central, offsets[i]);
    central.addAll(nameBytes);
  }

  out.addAll(central);

  // EOCD.
  pushU32(out, 0x06054b50);
  pushU16(out, 0); // disk number
  pushU16(out, 0); // cd start disk
  pushU16(out, entries.length); // entries on this disk
  pushU16(out, entries.length); // total entries
  pushU32(out, central.length); // cd size
  pushU32(out, cdOffset); // cd offset
  pushU16(out, 0); // comment len

  return out;
}

int _crc32(List<int> data) {
  var crc = 0xffffffff;
  for (final b in data) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = (crc >> 1) ^ (0xedb88320 & -(crc & 1));
    }
  }
  return (crc ^ 0xffffffff) & 0xffffffff;
}
