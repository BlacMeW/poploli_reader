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
    final entries = await _readZipEntries(path);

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

    // 3. Read each spine item as XHTML chapter.
    final chapters = <BookChapter>[];
    for (final entry in spineIds.entries) {
      final href = manifest[entry.value];
      if (href == null) continue;
      final lowerHref = href.toLowerCase();
      if (lowerHref.endsWith('.css') ||
          lowerHref.endsWith('.jpg') ||
          lowerHref.endsWith('.jpeg') ||
          lowerHref.endsWith('.png') ||
          lowerHref.endsWith('.gif') ||
          lowerHref.endsWith('.svg')) {
        continue;
      }
      final decoded = _decodeUri(href);
      var content = entries[_normalizePath(opfDir + decoded)];
      // Some EPUBs keep the raw percent-encoded name inside the zip.
      content ??= entries[_normalizePath(opfDir + href)];
      if (content == null) continue;
      final paragraphs = _htmlToParagraphs(content);
      if (paragraphs.isEmpty) continue;
      chapters.add(
        BookChapter(
          id: 'ch-${chapters.length}',
          title:
              _extractTag(content, 'h1') ??
              _extractTag(content, 'title') ??
              'Chapter ${chapters.length + 1}',
          paragraphs: paragraphs,
        ),
      );
    }

    if (chapters.isEmpty) {
      throw const BookParseException('No readable chapters found in EPUB');
    }

    return ParsedBook(title: title, author: author, chapters: chapters);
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

  /// Reads a zip archive and returns a map of entry-name -> decoded string.
  ///
  /// Uses the `archive` package instead of a hand-rolled ZIP reader so that
  /// real-world EPUBs (Zip64, data descriptors / streaming flag, etc.)
  /// produced by tools like Calibre and Adobe Digital Editions work too.
  static Future<Map<String, String>> _readZipEntries(String path) async {
    final bytes = await File(path).readAsBytes();
    final result = <String, String>{};
    for (final entry in ZipDecoder().decodeBytes(bytes)) {
      if (!entry.isFile) continue;
      try {
        result[entry.name] =
            utf8.decode(entry.content as List<int>, allowMalformed: true);
      } catch (_) {
        // skip undecodable entry
      }
    }
    return result;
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
