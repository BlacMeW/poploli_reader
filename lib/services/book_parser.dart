import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';

import '../models/models.dart';

/// Parses ebook files (EPUB / TXT) into chapters of paragraphs.
class BookParser {
  /// Parse the file at [path] into a [ParsedBook].
  static Future<ParsedBook> parse(String path) async {
    final file = File(path);
    if (!await file.exists()) {
      throw BookParseException('File does not exist: $path');
    }
    final lower = path.toLowerCase();
    if (lower.endsWith('.epub')) {
      return _parseEpub(path);
    }
    return _parseTxt(path);
  }

  // ---------------------------------------------------------------- TXT ---

  static Future<ParsedBook> _parseTxt(String path) async {
    final file = File(path);
    final name = file.uri.pathSegments.last;
    var raw = await file.readAsString();

    // Split into chapters on common chapter headings.
    final chapterRegex = RegExp(
      r'^\s*((chapter|part|section|book|prologue|epilogue|chapter\s+\w+)\b[^\n]{0,80})$',
      caseSensitive: false,
      multiLine: true,
    );

    final chapters = <BookChapter>[];
    final lines = raw.split(RegExp('\\r?\\n'));

    String currentTitle = name;
    final buffer = <String>[];

    void flush() {
      final paragraphs = _groupParagraphs(buffer);
      if (paragraphs.isNotEmpty) {
        chapters.add(
          BookChapter(
            id: 'ch-${chapters.length}',
            title: currentTitle,
            paragraphs: paragraphs,
          ),
        );
      }
      buffer.clear();
    }

    for (final line in lines) {
      if (chapterRegex.hasMatch(line.trim()) && line.trim().length <= 80) {
        flush();
        currentTitle = line.trim();
      } else {
        buffer.add(line);
      }
    }
    flush();

    if (chapters.isEmpty) {
      chapters.add(BookChapter(id: 'ch-0', title: name, paragraphs: const []));
    }

    return ParsedBook(title: name, author: null, chapters: chapters);
  }

  static List<String> _groupParagraphs(List<String> lines) {
    final paragraphs = <String>[];
    final buffer = StringBuffer();
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        if (buffer.isNotEmpty) {
          paragraphs.add(buffer.toString());
          buffer.clear();
        }
      } else {
        if (buffer.isNotEmpty) buffer.write(' ');
        buffer.write(trimmed);
      }
    }
    if (buffer.isNotEmpty) paragraphs.add(buffer.toString());
    return paragraphs;
  }

  // ---------------------------------------------------------------- EPUB ---

  static Future<ParsedBook> _parseEpub(String path) async {
    // EPUB is a zip; use dart:io Process with unzip if available, otherwise
    // do a minimal in-Dart zip reader for stored/deflated entries.
    final zip = await _readZipEntries(path);
    final entries = zip.text;

    // 1. Find container.xml -> OPF path
    final container = entries['META-INF/container.xml'];
    if (container == null) {
      throw const BookParseException('Invalid EPUB: missing container.xml');
    }
    final opfPath = _extractOpfPath(container);
    if (opfPath == null) {
      throw const BookParseException('Invalid EPUB: cannot find OPF file');
    }

    final opfDir = opfPath.contains('/')
        ? opfPath.substring(0, opfPath.lastIndexOf('/') + 1)
        : '';
    final opfXml = entries[opfPath];
    if (opfXml == null) {
      throw BookParseException('Invalid EPUB: missing OPF file $opfPath');
    }

    // 2. Parse metadata + spine
    final title = _extractTag(opfXml, 'title') ?? _fallbackTitle(opfPath);
    final author = _extractCreator(opfXml);
    final spineIds = _extractSpine(opfXml);
    final manifest = _extractManifest(opfXml);
    final imageManifest = _extractImageManifest(opfXml);

    // 3. Read each spine item as XHTML chapter.
    final chapters = <BookChapter>[];
    final bookImages = <String, List<int>>{};
    for (final entry in spineIds.entries) {
      final href = manifest[entry.value];
      if (href == null) continue;
      final lowerHref = href.toLowerCase();
      if (lowerHref.endsWith('.css') ||
          lowerHref.endsWith('.jpg') ||
          lowerHref.endsWith('.jpeg') ||
          lowerHref.endsWith('.png') ||
          lowerHref.endsWith('.gif') ||
          lowerHref.endsWith('.svg') ||
          lowerHref.endsWith('.webp') ||
          lowerHref.endsWith('.bmp') ||
          lowerHref.endsWith('.avif') ||
          lowerHref.endsWith('.jpe') ||
          lowerHref.endsWith('.tif') ||
          lowerHref.endsWith('.tiff')) {
        continue;
      }
      final decoded = _decodeUri(href);
      var content = entries[_normalizePath(opfDir + decoded)];
      // Some EPUBs keep the raw percent-encoded name inside the zip.
      content ??= entries[_normalizePath(opfDir + href)];
      if (content == null) continue;
      final paragraphs = <String>[];
      final imageEntries = <int, String>{};
      if (content.toLowerCase().contains('<img')) {
        _htmlToParagraphsWithImages(
          content,
          paragraphs,
          imageEntries,
          opfDir,
          imageManifest,
          zip.binary,
          bookImages,
        );
      } else {
        paragraphs.addAll(_htmlToParagraphs(content));
      }
      if (paragraphs.isEmpty) continue;
      chapters.add(
        BookChapter(
          id: 'ch-${chapters.length}',
          title:
              _extractTag(content, 'h1') ??
              _extractTag(content, 'title') ??
              'Chapter ${chapters.length + 1}',
          paragraphs: paragraphs,
          imageEntries: imageEntries,
        ),
      );
    }

    if (chapters.isEmpty) {
      throw const BookParseException('No readable chapters found in EPUB');
    }

    return ParsedBook(
      title: title,
      author: author,
      chapters: chapters,
      imageBytes: bookImages,
    );
  }

  static String _fallbackTitle(String opfPath) {
    final name = opfPath.split('/').last;
    return name.replaceAll(RegExp('\\.opf\$'), '');
  }

  static String _decodeUri(String href) {
    if (!href.contains('%')) return href;
    try {
      return Uri.decodeComponent(href);
    } catch (_) {
      return href;
    }
  }

  static String _normalizePath(String p) {
    final parts = <String>[];
    for (final seg in p.split('/')) {
      if (seg == '.' || seg.isEmpty) continue;
      if (seg == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(seg);
      }
    }
    return parts.join('/');
  }

  /// Reads a zip archive and splits entries into decoded text and raw binary.
  ///
  /// Text entries (everything except known image extensions) are utf8-decoded;
  /// image bytes are kept as-is so the reader can render them inline.
  static Future<({Map<String, String> text, Map<String, List<int>> binary})>
  _readZipEntries(String path) async {
    final bytes = await File(path).readAsBytes();
    final text = <String, String>{};
    final binary = <String, List<int>>{};
    for (final entry in ZipDecoder().decodeBytes(bytes)) {
      if (!entry.isFile) continue;
      if (_isImageEntry(entry.name)) {
        binary[entry.name] = entry.content as List<int>;
        continue;
      }
      try {
        text[entry.name] = utf8.decode(
          entry.content as List<int>,
          allowMalformed: true,
        );
      } catch (_) {
        // skip undecodable entry
      }
    }
    return (text: text, binary: binary);
  }

  static bool _isImageEntry(String name) {
    final lower = name.toLowerCase();
    return lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.bmp') ||
        lower.endsWith('.svg') ||
        lower.endsWith('.avif') ||
        lower.endsWith('.jpe') ||
        lower.endsWith('.tif') ||
        lower.endsWith('.tiff');
  }
}

class BookParseException implements Exception {
  final String message;
  const BookParseException(this.message);
  @override
  String toString() => message;
}

// ------------------------------------------------------- tiny XML tools ---

String? _extractOpfPath(String containerXml) {
  final m = RegExp('full-path\\s*=\\s*"([^"]+)"').firstMatch(containerXml);
  return m?.group(1);
}

String? _extractTag(String xml, String tag) {
  final m = RegExp(
    '<(?:[^:>\\s]+:)?$tag(?=[\\s>])[^>]*>([^<]+)</(?:[^:>\\s]+:)?$tag>',
    caseSensitive: false,
  ).firstMatch(xml);
  final value = m?.group(1)?.trim();
  if (value == null || value.isEmpty) return null;
  return _unescapeXml(value);
}

/// Extracts dc:creator handling possible prefix.
String? _extractCreator(String opfXml) {
  final m = RegExp(
    '<[^>]*creator[^>]*>([^<]+)</[^>]*creator>',
    caseSensitive: false,
  ).firstMatch(opfXml);
  final value = m?.group(1)?.trim();
  if (value == null || value.isEmpty) return null;
  return _unescapeXml(value);
}

/// Returns map of spine idref -> ordered list of hrefs is wrong; instead we
/// return the ordered list of idrefs and the manifest map id -> href.
Map<String, String> _extractManifest(String opfXml) {
  final manifest = <String, String>{};
  final tagRe = RegExp('<item\\b[^>]*>', caseSensitive: false);
  final idRe = RegExp('id\\s*=\\s*["\']([^"\']+)["\']', caseSensitive: false);
  final hrefRe = RegExp(
    'href\\s*=\\s*["\']([^"\']+)["\']',
    caseSensitive: false,
  );
  final typeRe = RegExp(
    'media-type\\s*=\\s*["\']([^"\']+)["\']',
    caseSensitive: false,
  );
  for (final m in tagRe.allMatches(opfXml)) {
    final tag = m.group(0)!;
    final id = idRe.firstMatch(tag)?.group(1);
    final href = hrefRe.firstMatch(tag)?.group(1);
    if (id == null || href == null) continue;
    final type = typeRe.firstMatch(tag)?.group(1)?.toLowerCase() ?? '';
    if (type.startsWith('image/') ||
        type == 'text/css' ||
        type.startsWith('audio/') ||
        type.startsWith('video/')) {
      continue;
    }
    manifest[id] = _unescapeXml(href);
  }
  return manifest;
}

/// Extracts manifest image items: id -> href (entity-unescaped, ready for
/// direct zip lookups after URI decoding).
Map<String, String> _extractImageManifest(String opfXml) {
  final manifest = <String, String>{};
  final tagRe = RegExp('<item\\b[^>]*>', caseSensitive: false);
  final idRe = RegExp('id\\s*=\\s*["\']([^"\']+)["\']', caseSensitive: false);
  final hrefRe = RegExp(
    'href\\s*=\\s*["\']([^"\']+)["\']',
    caseSensitive: false,
  );
  final typeRe = RegExp(
    'media-type\\s*=\\s*["\']([^"\']+)["\']',
    caseSensitive: false,
  );
  for (final m in tagRe.allMatches(opfXml)) {
    final tag = m.group(0)!;
    final id = idRe.firstMatch(tag)?.group(1);
    final href = hrefRe.firstMatch(tag)?.group(1);
    if (id == null || href == null) continue;
    final type = typeRe.firstMatch(tag)?.group(1)?.toLowerCase() ?? '';
    if (!type.startsWith('image/')) continue;
    manifest[id] = _unescapeXml(href);
  }
  return manifest;
}

Map<String, String> _extractSpine(String opfXml) {
  // Returns ordered map: toc item idref -> '' and (index -> idref).
  final ordered = <String, String>{};
  final spineMatch = RegExp(
    '<spine[^>]*>([\\s\\S]*?)</spine>',
    caseSensitive: false,
  ).firstMatch(opfXml);
  final body = spineMatch?.group(1) ?? '';
  final tagRe = RegExp('<itemref\\b[^>]*>', caseSensitive: false);
  final idrefRe = RegExp(
    'idref\\s*=\\s*["\\\']([^"\\\']+)["\\\']',
    caseSensitive: false,
  );
  final linearRe = RegExp(
    'linear\\s*=\\s*["\\\']?no["\\\']?',
    caseSensitive: false,
  );
  var i = 0;
  for (final m in tagRe.allMatches(body)) {
    final tag = m.group(0)!;
    if (linearRe.hasMatch(tag)) {
      continue; // linear="no": not a reading-order item
    }
    final idref = idrefRe.firstMatch(tag)?.group(1);
    if (idref == null) continue;
    ordered['$i'] = idref;
    i++;
  }
  return ordered;
}

String _unescapeXml(String s) {
  var out = s
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'");
  // Numeric character references: &#65; and &#x41;
  out = out.replaceAllMapped(RegExp('&#x([0-9a-fA-F]+);'), (m) {
    final cp = int.tryParse(m.group(1)!, radix: 16);
    return cp == null ? m.group(0)! : String.fromCharCode(cp);
  });
  out = out.replaceAllMapped(RegExp('&#(\\d+);'), (m) {
    final cp = int.tryParse(m.group(1)!);
    return cp == null ? m.group(0)! : String.fromCharCode(cp);
  });
  return out;
}

List<String> _htmlToParagraphs(String html) {
  // Strip comments, scripts, styles.
  var text = html
      .replaceAll(RegExp('<!--[\\s\\S]*?-->'), '')
      .replaceAll(
        RegExp(
          '<script[\\s\\S]*?</script>',
          caseSensitive: false,
          dotAll: true,
        ),
        '',
      )
      .replaceAll(
        RegExp('<style[\\s\\S]*?</style>', caseSensitive: false, dotAll: true),
        '',
      );

  final paragraphs = <String>[];
  // Split on block-level elements; capture inner text of each.
  final blockRe = RegExp(
    r'<(p|div|h[1-6]|li|blockquote|section|article)\b[^>]*>([\s\S]*?)</\1>',
    caseSensitive: false,
    dotAll: true,
  );
  for (final m in blockRe.allMatches(text)) {
    final inner = m.group(2)!;
    final plain = _stripTags(inner).trim();
    if (plain.isNotEmpty) paragraphs.add(plain);
  }

  if (paragraphs.isNotEmpty) return paragraphs;

  // Fallback: whole body text grouped by line breaks.
  final plain = _stripTags(text).trim();
  if (plain.isEmpty) return const [];
  return plain
      .split(RegExp('\\n{2,}|\\n'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
}

/// Token walker matching opening/closing block tags and <img> tags.
final RegExp _paraTokenRe = RegExp(
  r'<(p|div|h[1-6]|li|blockquote|section|article)\b[^>]*>'
  r'|</(p|div|h[1-6]|li|blockquote|section|article)\s*>'
  r'|<img\b[^>]*/?>',
  caseSensitive: false,
);

/// Converts [html] to paragraph text, appending to [out]. When [imageEntries]
/// is non-null, every `<img>` tag whose bytes resolve closes the current
/// paragraph, appends an empty-string slot to [out], and records
/// [imageEntries][slotIndex] -> zip entry name. Resolved bytes are
/// accumulated into [bookImages] keyed by entry name.
void _htmlToParagraphsWithImages(
  String html,
  List<String> out,
  Map<int, String>? imageEntries,
  String opfDir,
  Map<String, String> imageManifest,
  Map<String, List<int>> binary,
  Map<String, List<int>> bookImages,
) {
  var text = html
      .replaceAll(RegExp('<!--[\\s\\S]*?-->'), '')
      .replaceAll(
        RegExp(
          '<script[\\s\\S]*?</script>',
          caseSensitive: false,
          dotAll: true,
        ),
        '',
      )
      .replaceAll(
        RegExp('<style[\\s\\S]*?</style>', caseSensitive: false, dotAll: true),
        '',
      );

  final buf = StringBuffer();

  void flush() {
    final raw = buf.toString();
    buf.clear();
    final plain = _stripTags(raw).replaceAll('\u00a0', ' ').trim();
    if (plain.isEmpty) return;
    out.add(plain);
  }

  int pos = 0;
  for (final m in _paraTokenRe.allMatches(text)) {
    if (m.start > pos) buf.write(text.substring(pos, m.start));
    pos = m.end;
    final openTag = m.group(1);
    final closeTag = m.group(2);
    if (openTag != null) {
      // New block starts: flush whatever text preceded it.
      flush();
    } else if (closeTag != null) {
      flush();
    } else if (imageEntries != null) {
      // <img ...>: close current paragraph, then emit the image slot.
      flush();
      final entry = _resolveImageEntry(
        m.group(0)!,
        opfDir,
        imageManifest,
        binary,
      );
      if (entry != null) {
        imageEntries[out.length] = entry;
        bookImages.putIfAbsent(entry, () => binary[entry]!);
        out.add('');
      }
    }
  }
  if (pos < text.length) buf.write(text.substring(pos));
  flush();
}

/// Resolves an `<img>` tag to a zip entry name holding the image bytes.
String? _resolveImageEntry(
  String imgTag,
  String opfDir,
  Map<String, String> imageManifest,
  Map<String, List<int>> binary,
) {
  final srcMatch =
      RegExp('src\\s*=\\s*"([^"]*)"').firstMatch(imgTag) ??
      RegExp("src\\s*=\\s*'([^']*)'").firstMatch(imgTag);
  if (srcMatch == null) return null;
  final href = srcMatch.group(1)!;
  // XML-escape first (e.g. `&amp;`), then percent-decode: EPUB img src
  // values are entity-escaped inside XHTML, so `a&amp;b.png` must be
  // unescaped before it can match a zip entry named `a&b.png`.
  final decoded = BookParser._decodeUri(_unescapeXml(href));
  final candidates = <String>[
    BookParser._normalizePath(opfDir + decoded),
    BookParser._normalizePath(decoded),
    decoded,
    BookParser._normalizePath(opfDir + href),
    href,
  ];
  for (final c in candidates) {
    if (binary.containsKey(c)) return c;
  }
  // Fall back to manifest image hrefs with a matching basename. Manifest
  // hrefs are relative to the OPF directory, so try both prefixed and
  // root-relative zip names, and both decoded and raw forms.
  final base = decoded.split('/').last.toLowerCase();
  for (final href2 in imageManifest.values) {
    final d2 = BookParser._decodeUri(href2);
    if (d2.split('/').last.toLowerCase() != base &&
        href2.split('/').last.toLowerCase() != base) {
      continue;
    }
    for (final h in {d2, href2}) {
      for (final n in {
        BookParser._normalizePath(opfDir + h),
        BookParser._normalizePath(h),
        h,
      }) {
        if (binary.containsKey(n)) return n;
      }
    }
  }
  return null;
}

String _stripTags(String html) {
  return html
      .replaceAll(RegExp('<br\\s*/?>'), '\n')
      .replaceAll(RegExp('<[^>]*>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'");
}
