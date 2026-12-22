import 'dart:convert';
import 'dart:io';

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
      expect(book.chapters[1].paragraphs[0],
          'Once upon a time in a distant land.');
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

    test('throws for a non-zip file with .epub extension', () async {
      final file = File('${tmp.path}/fake.epub');
      file.writeAsStringSync('not a zip at all');

      expect(
        BookParser.parse(file.path),
        throwsA(isA<BookParseException>()),
      );
    });
  });
}

// ---------------------------------------------------------- zip builder ---

/// Builds a minimal EPUB in memory using stored (method 0) zip entries.
List<int> _buildMiniEpub() {
  const container = '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''';

  const opf = '''<?xml version="1.0"?>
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
</package>''';

  const ch1 = '''<?xml version="1.0"?>
<html><body><h1>Chapter One</h1><p>First chapter text.</p></body></html>''';

  const ch2 = '''<?xml version="1.0"?>
<html><body><h1>Chapter Two</h1><p>Second chapter text.</p></body></html>''';

  final entries = <_ZipEntry>[
    _ZipEntry('mimetype', 'application/epub+zip'),
    _ZipEntry('META-INF/container.xml', container),
    _ZipEntry('OEBPS/content.opf', opf),
    _ZipEntry('OEBPS/chapter1.xhtml', ch1),
    _ZipEntry('OEBPS/chapter2.xhtml', ch2),
  ];

  return _writeStoredZip(entries);
}

class _ZipEntry {
  final String name;
  final String content;
  _ZipEntry(this.name, this.content);
}

List<int> _writeStoredZip(List<_ZipEntry> entries) {
  final out = <int>[];
  final central = <int>[];

  void pushU16(int v) => out.addAll([v & 0xff, (v >> 8) & 0xff]);
  void pushU32(int v) =>
      out.addAll([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]);

  final offsets = <int>[];

  for (final e in entries) {
    offsets.add(out.length);
    final nameBytes = latin1.encode(e.name);
    final data = latin1.encode(e.content);

    // Local file header.
    final crc = _crc32(data);
    pushU32(0x04034b50);
    pushU16(20); // version
    pushU16(0); // flags
    pushU16(0); // method: stored
    pushU16(0); // mod time
    pushU16(0); // mod date
    pushU32(crc);
    pushU32(data.length);
    pushU32(data.length);
    pushU16(nameBytes.length);
    pushU16(0); // extra len
    out.addAll(nameBytes);
    out.addAll(data);
  }

  final cdOffset = out.length;

  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final nameBytes = latin1.encode(e.name);
    final dataLen = latin1.encode(e.content).length;

    central.addAll([0x50, 0x4b, 0x01, 0x02]); // signature
    central.addAll([20, 0, 20, 0]); // versions
    central.addAll([0, 0]); // flags
    central.addAll([0, 0]); // method stored
    central.addAll([0, 0]); // time
    central.addAll([0, 0]); // date
    final crc = _crc32(latin1.encode(e.content));
    central.addAll([crc & 0xff, (crc >> 8) & 0xff, (crc >> 16) & 0xff, (crc >> 24) & 0xff]);
    central.addAll([dataLen & 0xff, (dataLen >> 8) & 0xff, (dataLen >> 16) & 0xff, (dataLen >> 24) & 0xff]);
    central.addAll([dataLen & 0xff, (dataLen >> 8) & 0xff, (dataLen >> 16) & 0xff, (dataLen >> 24) & 0xff]);
    central.addAll([nameBytes.length & 0xff, (nameBytes.length >> 8) & 0xff]);
    central.addAll([0, 0, 0, 0]); // extra, comment
    central.addAll([0, 0]); // disk number start
    central.addAll([0, 0]); // internal attrs
    central.addAll([0, 0, 0, 0]); // external attrs
    central.addAll([offsets[i] & 0xff, (offsets[i] >> 8) & 0xff, (offsets[i] >> 16) & 0xff, (offsets[i] >> 24) & 0xff]);
    central.addAll(nameBytes);
  }

  out.addAll(central);

  // EOCD.
  pushU32(0x06054b50);
  pushU16(0); // disk number
  pushU16(0); // cd start disk
  pushU16(entries.length); // entries on this disk
  pushU16(entries.length); // total entries
  pushU32(central.length); // cd size
  pushU32(cdOffset); // cd offset
  pushU16(0); // comment len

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
