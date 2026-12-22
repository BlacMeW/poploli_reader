import 'dart:io';
import 'dart:math' as math;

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
    final lines = raw.split(RegExp(r'\r?\n'));

    String currentTitle = name;
    final buffer = <String>[];

    void flush() {
      final paragraphs = _groupParagraphs(buffer);
      if (paragraphs.isNotEmpty) {
        chapters.add(BookChapter(
          id: 'ch-${chapters.length}',
          title: currentTitle,
          paragraphs: paragraphs,
        ));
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
    final title =
        _extractTag(opfXml, 'title') ?? _fallbackTitle(opfPath);
    final author = _extractCreator(opfXml);
    final spineIds = _extractSpine(opfXml);
    final manifest = _extractManifest(opfXml);

    // 3. Read each spine item as XHTML chapter.
    final chapters = <BookChapter>[];
    for (final entry in spineIds.entries) {
      final href = manifest[entry.value];
      if (href == null) continue;
      final normalized = _normalizePath(opfDir + href);
      final content = entries[normalized];
      if (content == null) continue;
      final paragraphs = _htmlToParagraphs(content);
      if (paragraphs.isEmpty) continue;
      chapters.add(BookChapter(
        id: 'ch-${chapters.length}',
        title: _extractTag(content, 'h1') ??
            _extractTag(content, 'title') ??
            'Chapter ${chapters.length + 1}',
        paragraphs: paragraphs,
      ));
    }

    if (chapters.isEmpty) {
      throw const BookParseException('No readable chapters found in EPUB');
    }

    return ParsedBook(title: title, author: author, chapters: chapters);
  }

  static String _fallbackTitle(String opfPath) {
    final name = opfPath.split('/').last;
    return name.replaceAll(RegExp(r'\.opf$'), '');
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

  // ------------------------------------------------------- minimal zip ----

  /// Reads a zip archive and returns a map of entry-name -> decoded string.
  static Future<Map<String, String>> _readZipEntries(String path) async {
    final bytes = await File(path).readAsBytes();
    return _ZipReader.readAsStrings(bytes);
  }
}

/// Minimal ZIP reader supporting stored (0) and deflate (8) methods.
class _ZipReader {
  static Map<String, String> readAsStrings(List<int> data) {
    final result = <String, String>{};
    // Find End of Central Directory record.
    final eocdOffset = _findEocd(data);
    if (eocdOffset < 0) {
      throw const BookParseException('Not a valid zip/EPUB file');
    }
    final entryCount = _u16(data, eocdOffset + 10);
    final cdOffset = _u32(data, eocdOffset + 16);

    var p = cdOffset;
    for (var i = 0; i < entryCount; i++) {
      if (p + 46 > data.length || _u32(data, p) != 0x02014b50) break;
      final method = _u16(data, p + 10);
      final compSize = _u32(data, p + 20);
      final uncompSize = _u32(data, p + 24);
      final nameLen = _u16(data, p + 28);
      final extraLen = _u16(data, p + 30);
      final commentLen = _u16(data, p + 32);
      final localHeaderOffset = _u32(data, p + 42);
      final name =
          String.fromCharCodes(data.sublist(p + 46, p + 46 + nameLen));

      // Read local header to find data start.
      final lh = localHeaderOffset;
      if (lh + 30 <= data.length && _u32(data, lh) == 0x04034b50) {
        final lhNameLen = _u16(data, lh + 26);
        final lhExtraLen = _u16(data, lh + 28);
        final dataStart = lh + 30 + lhNameLen + lhExtraLen;
        final end = math.min(dataStart + compSize, data.length);
        final raw = data.sublist(dataStart, end);

        String? content;
        if (method == 0) {
          content = String.fromCharCodes(raw);
        } else if (method == 8) {
          try {
            content = String.fromCharCodes(ZLibDecoder().convert(raw));
          } catch (_) {
            content = null; // skip undecodable entry
          }
        }
        if (content != null && uncompSize >= 0) {
          result[name] = content;
        }
      }
      p += 46 + nameLen + extraLen + commentLen;
    }
    return result;
  }

  static int _findEocd(List<int> data) {
    for (var i = data.length - 22; i >= 0 && i > data.length - 65557; i--) {
      if (_u32(data, i) == 0x06054b50) return i;
    }
    return -1;
  }

  static int _u16(List<int> d, int i) =>
      i + 1 < d.length ? d[i] | (d[i + 1] << 8) : 0;

  static int _u32(List<int> d, int i) => i + 3 < d.length
      ? d[i] | (d[i + 1] << 8) | (d[i + 2] << 16) | (d[i + 3] << 24)
      : 0;
}

class BookParseException implements Exception {
  final String message;
  const BookParseException(this.message);
  @override
  String toString() => message;
}

// ------------------------------------------------------- tiny XML tools ---

String? _extractOpfPath(String containerXml) {
  final m =
      RegExp(r'full-path\s*=\s*"([^"]+)"').firstMatch(containerXml);
  return m?.group(1);
}

String? _extractTag(String xml, String tag) {
  final m = RegExp('<(?:[^:>\\s]+:)?$tag(?=[\\s>])[^>]*>([^<]+)</(?:[^:>\\s]+:)?$tag>',
          caseSensitive: false)
      .firstMatch(xml);
  final value = m?.group(1)?.trim();
  if (value == null || value.isEmpty) return null;
  return _unescapeXml(value);
}

/// Extracts dc:creator handling possible prefix.
String? _extractCreator(String opfXml) {
  final m = RegExp(r'<[^>]*creator[^>]*>([^<]+)</[^>]*creator>',
          caseSensitive: false)
      .firstMatch(opfXml);
  final value = m?.group(1)?.trim();
  if (value == null || value.isEmpty) return null;
  return _unescapeXml(value);
}

/// Returns map of spine idref -> ordered list of hrefs is wrong; instead we
/// return the ordered list of idrefs and the manifest map id -> href.
Map<String, String> _extractManifest(String opfXml) {
  final manifest = <String, String>{};
  final re = RegExp(r'<item\s[^>]*id="([^"]+)"[^>]*href="([^"]+)"[^>]*>',
      caseSensitive: false);
  for (final m in re.allMatches(opfXml)) {
    manifest[m.group(1)!] = _unescapeXml(m.group(2)!);
  }
  // Some OPFs put href before id.
  final re2 = RegExp(r'<item\s[^>]*href="([^"]+)"[^>]*id="([^"]+)"',
      caseSensitive: false);
  for (final m in re2.allMatches(opfXml)) {
    manifest.putIfAbsent(m.group(2)!, () => _unescapeXml(m.group(1)!));
  }
  return manifest;
}

Map<String, String> _extractSpine(String opfXml) {
  // Returns ordered map: toc item idref -> '' and (index -> idref).
  final ordered = <String, String>{};
  final spineMatch =
      RegExp(r'<spine[^>]*>([\s\S]*?)</spine>', caseSensitive: false)
          .firstMatch(opfXml);
  final body = spineMatch?.group(1) ?? '';
  final re = RegExp(r'<itemref\s[^>]*idref="([^"]+)"', caseSensitive: false);
  var i = 0;
  for (final m in re.allMatches(body)) {
    ordered['$i'] = m.group(1)!;
    i++;
  }
  return ordered;
}

String _unescapeXml(String s) => s
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'");

List<String> _htmlToParagraphs(String html) {
  // Strip comments, scripts, styles.
  var text = html
      .replaceAll(RegExp(r'<!--[\s\S]*?-->'), '')
      .replaceAll(RegExp(r'<script[\s\S]*?</script>',
          caseSensitive: false, dotAll: true), '')
      .replaceAll(RegExp(r'<style[\s\S]*?</style>',
          caseSensitive: false, dotAll: true), '');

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
      .split(RegExp(r'\n{2,}|\n'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
}

String _stripTags(String html) {
  return html
      .replaceAll(RegExp(r'<br\s*/?>'), '\n')
      .replaceAll(RegExp(r'<[^>]*>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'");
}
