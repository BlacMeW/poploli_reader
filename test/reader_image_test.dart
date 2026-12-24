import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poploli_reader/models/models.dart';
import 'package:poploli_reader/screens/reader_screen.dart';
import 'package:poploli_reader/services/llm_client.dart';
import 'package:poploli_reader/services/settings_repository.dart';
import 'package:poploli_reader/state/app_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A real 2x2 red PNG (RGB, no alpha). Unlike the tiny non-decodable byte
/// stubs in book_parser_test.dart, this one can actually be rasterized by
/// `ui.instantiateImageCodec`, so it exercises the full render path.
final List<int> _png2x2Red = Uint8List.fromList(<int>[
  137, 80, 78, 71, 13, 10, 26, 10, // PNG signature
  0, 0, 0, 13, 73, 72, 68, 82, // IHDR
  0, 0, 0, 2, 0, 0, 0, 2, // width 2, height 2
  8, 2, 0, 0, 0, // 8-bit RGB
  253, 212, 154, 115, // CRC
  0, 0, 0, 16, 73, 68, 65, 84, // IDAT
  120, 218, 99, 248, 207, 192, 0, 68, 12, 16, 10, 0, 31, 238, 3, 253, 99, 94,
  187, 91, // zlib stream
  0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130, // IEND + CRC
]);

Future<void> loadRoboto() async {
  final fonts =
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts';
  final loader = FontLoader('Roboto');
  for (final weight in ['Regular', 'Medium', 'Bold']) {
    final bytes = File('$fonts/Roboto-$weight.ttf').readAsBytesSync();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}

void main() {
  setUpAll(loadRoboto);

  late Directory dir;
  late AppState state;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('reader_image_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Widget app(Widget home) => ChangeNotifierProvider.value(
    value: state,
    child: MaterialApp(
      theme: ThemeData(
        brightness: Brightness.dark,
        appBarTheme: const AppBarTheme(
          titleTextStyle: TextStyle(fontSize: 20, color: Colors.white),
        ),
      ),
      home: home,
    ),
  );

  testWidgets('inline EPUB image renders via Image.memory in ReaderScreen', (
    tester,
  ) async {
    const container = """<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>""";

    const opf = """<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Image Book</dc:title>
    <dc:creator>Test Author</dc:creator>
  </metadata>
  <manifest>
    <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
    <item id="pic" href="Images/pic.png" media-type="image/png"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
  </spine>
</package>""";

    // Image appears early so it lands on the first rendered page.
    const chapter = """<?xml version="1.0"?>
<html><body><h1>With Image</h1><p>Before.</p><p><img src="Images/pic.png" alt="pic"/></p><p>After.</p></body></html>""";

    final epubPath = '${dir.path}/with-image.epub';
    File(epubPath).writeAsBytesSync(
      _writeZip(<_ZipEntry>[
        _ZipEntry('mimetype', 'application/epub+zip'),
        _ZipEntry('META-INF/container.xml', container),
        _ZipEntry('OEBPS/content.opf', opf),
        _ZipEntry('OEBPS/chapter1.xhtml', chapter),
        _ZipEntry.raw('OEBPS/Images/pic.png', _png2x2Red),
      ]),
    );

    final book = Book(
      id: 'img-book-1',
      title: 'Image Book',
      filePath: epubPath,
      format: BookFormat.epub,
      addedAt: DateTime(2026),
    );

    state = AppState(
      repo: SettingsRepository(),
      llm: LlmClient(
        httpClient: MockClient((_) async => http.Response('{}', 200)),
      ),
    );

    // openBook parses the zip and reads image bytes off the real filesystem,
    // which needs genuine async I/O, hence runAsync.
    await tester.runAsync(() async {
      await state.loadReaderPrefs();
      await state.openBook(book);
    });

    // openBook swallows exceptions into state.parseError; surface it so a
    // fixture/zip problem fails with the real exception text.
    expect(
      state.parseError,
      isNull,
      reason: 'openBook failed to parse the fixture EPUB: '
          '${state.parseError}',
    );

    await tester.pumpWidget(app(ReaderScreen(book: book)));
    // First build has no page metrics yet; subsequent frames rebuild with
    // real metrics so pagination kicks in, then async image-ratio decoding
    // and the memory image settle.
    await tester.runAsync(() async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    });
    await tester.pumpAndSettle();

    // A full-width image reserves height = width * ratio, so it overflows an
    // 800x600 test viewport on its own and paginates onto the next page.
    // Page forward (space) until the image page shows up; a missing image
    // then fails here instead of looping forever.
    var found = find.byType(Image).evaluate().isNotEmpty;
    for (var i = 0; i < 5 && !found; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      found = find.byType(Image).evaluate().isNotEmpty;
    }

    expect(
      find.byType(Image),
      findsWidgets,
      reason: 'the inline EPUB image never rendered on any page',
    );

    final imageWidget = tester.widgetList<Image>(find.byType(Image)).firstWhere(
      (w) => w.image is MemoryImage,
    );
    final memoryImage = imageWidget.image as MemoryImage;
    expect(
      memoryImage.bytes,
      orderedEquals(_png2x2Red),
      reason: 'ReaderScreen must render the image bytes extracted from the '
          'EPUB zip entry, not a placeholder or empty buffer.',
    );

    expect(tester.takeException(), isNull);
  });
}

class _ZipEntry {
  final String name;
  final List<int> bytes;
  _ZipEntry(this.name, String content) : bytes = utf8.encode(content);
  _ZipEntry.raw(this.name, this.bytes);
}

List<int> _writeZip(List<_ZipEntry> entries) {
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

    // Local file header (store method 0 — no compression needed).
    pushU32(out, 0x04034b50);
    pushU16(out, 20); // version
    pushU16(out, 0); // flags
    pushU16(out, 0); // method: store
    pushU16(out, 0); // mod time
    pushU16(out, 0); // mod date
    pushU32(out, crc);
    pushU32(out, e.bytes.length);
    pushU32(out, e.bytes.length);
    pushU16(out, nameBytes.length);
    pushU16(out, 0); // extra len
    out.addAll(nameBytes);
    out.addAll(e.bytes);
  }

  final cdOffset = out.length;

  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final nameBytes = utf8.encode(e.name);
    final crc = _crc32(e.bytes);

    central.addAll([0x50, 0x4b, 0x01, 0x02]); // signature
    central.addAll([20, 0, 20, 0]); // versions
    central.addAll([0, 0]); // flags
    pushU16(central, 0); // method: store
    central.addAll([0, 0]); // time
    central.addAll([0, 0]); // date
    pushU32(central, crc);
    pushU32(central, e.bytes.length);
    pushU32(central, e.bytes.length);
    pushU16(central, nameBytes.length);
    pushU16(central, 0); // extra len
    pushU16(central, 0); // comment len
    central.addAll([0, 0]); // disk number start
    central.addAll([0, 0]); // internal attrs
    central.addAll([0, 0, 0, 0]); // external attrs
    pushU32(central, offsets[entries.indexOf(e)]);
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
