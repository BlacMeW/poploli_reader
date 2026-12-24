import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../models/models.dart';
import '../services/book_parser.dart';
import '../services/style_rules.dart';
import '../state/app_state.dart';
import '../screens/reader_screen.dart';
import '../screens/settings_screen.dart';

class LibraryScreen extends StatelessWidget {
  const LibraryScreen({super.key});

  static String? _initialDirectory() {
    try {
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) return home;
    } catch (_) {}
    return null;
  }

  Future<void> _importBook(BuildContext context, AppState state) async {
    FilePickerResult? result;
    try {
      result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: false,
        // Work around a file_picker 8.x macOS bug: when initialDirectory is
        // null/empty the plugin sets NSOpenPanel.directoryURL to an invalid
        // relative URL and the dialog fails to open silently. Passing a valid
        // absolute path avoids that code path.
        initialDirectory: _initialDirectory(),
      );
    } catch (e) {
      // Surface any picker failure (plugin error, unsupported platform, etc.)
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('File picker error: $e')));
      }
      return;
    }
    final path = result?.files.single.path;
    if (path == null) return;

    try {
      await state.addBookFile(path);
    } on BookParseException catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not open book: ${e.message}')),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Could not open book: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final books = state.books;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Poplolli Reader'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            tooltip: 'Settings',
            onPressed: () => Navigator.of(
              context,
            ).push(MaterialPageRoute(builder: (_) => const SettingsScreen())),
          ),
          const SizedBox(width: 4),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _importBook(context, state),
        icon: const Icon(Icons.add_rounded),
        label: const Text('Import book'),
      ),
      body: !state.libraryLoaded
          ? const Center(child: CircularProgressIndicator())
          : books.isEmpty
          ? _EmptyLibrary(onImport: () => _importBook(context, state))
          : ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
              itemCount: books.length,
              separatorBuilder: (_, _) => const SizedBox(height: 12),
              itemBuilder: (context, i) => _BookTile(book: books[i]),
            ),
    );
  }
}

class _EmptyLibrary extends StatelessWidget {
  final VoidCallback onImport;

  const _EmptyLibrary({required this.onImport});

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 96,
              height: 96,
              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: 0.14),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.auto_stories_rounded,
                size: 44,
                color: colors.primary,
              ),
            ),
            const SizedBox(height: 24),
            Text(
              'Your library is empty',
              style: context.texts.titleLarge?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Import an EPUB or TXT file to start reading\nwith AI-powered translation.',
              textAlign: TextAlign.center,
              style: context.texts.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
                height: 1.5,
              ),
            ),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: onImport,
              icon: const Icon(Icons.add_rounded),
              label: const Text('Import your first book'),
            ),
          ],
        ),
      ),
    );
  }
}

class _BookTile extends StatelessWidget {
  final Book book;

  const _BookTile({required this.book});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final colors = context.colors;
    final progress = book.lastReadProgress;

    return Dismissible(
      key: ValueKey(book.id),
      direction: DismissDirection.endToStart,
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 22),
        decoration: BoxDecoration(
          color: colors.errorContainer,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Icon(
          Icons.delete_outline_rounded,
          color: colors.onErrorContainer,
        ),
      ),
      confirmDismiss: (_) => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Remove book?'),
          content: Text(
            '"${book.title}" will be removed from your library.\nThe file stays on your device.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: colors.error),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Remove'),
            ),
          ],
        ),
      ),
      onDismissed: (_) => state.deleteBook(book.id),
      child: Card(
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          hoverColor: colors.onSurface.withValues(alpha: 0.04),
          onTap: () => _openBook(context, state, book),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                _BookCover(book: book),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        book.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.texts.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      if (book.author != null && book.author!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          book.author!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.texts.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          _FormatBadge(format: book.format),
                          const SizedBox(width: 8),
                          _BookKindBadge(book: book),
                          const SizedBox(width: 8),
                          PopupMenuButton<BookKind>(
                            tooltip: 'Book type',
                            icon: Icon(
                              Icons.more_horiz_rounded,
                              size: 18,
                              color: colors.onSurfaceVariant.withValues(
                                alpha: 0.7,
                              ),
                            ),
                            onSelected: (kind) =>
                                state.setBookKindFor(book, kind),
                            itemBuilder: (context) => [
                              for (final kind in BookKind.values)
                                PopupMenuItem(
                                  value: kind,
                                  child: Text(
                                    kind == BookKind.fiction
                                        ? 'ရသ · Fiction'
                                        : 'သုတ · Non-fiction',
                                  ),
                                ),
                            ],
                          ),
                          if (progress > 0) ...[
                            const SizedBox(width: 8),
                            Expanded(
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(999),
                                child: LinearProgressIndicator(
                                  value: progress,
                                  minHeight: 5,
                                  backgroundColor: colors.primary.withValues(
                                    alpha: 0.15,
                                  ),
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    colors.primary,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '${(progress * 100).round()}%',
                              style: context.texts.labelSmall?.copyWith(
                                color: colors.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: colors.onSurface.withValues(alpha: 0.05),
                  ),
                  child: Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: colors.onSurfaceVariant.withValues(alpha: 0.7),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openBook(
    BuildContext context,
    AppState state,
    Book book,
  ) async {
    await state.openBook(book);
    if (!context.mounted) return;
    if (state.parseError != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open book: ${state.parseError}')),
      );
      return;
    }
    await Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => ReaderScreen(book: book)));
  }
}

/// Mini book cover: tinted rounded rectangle with the format's glyph.
class _BookCover extends StatelessWidget {
  final Book book;

  const _BookCover({required this.book});

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      width: 46,
      height: 62,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            colors.primary.withValues(alpha: 0.85),
            colors.primary.withValues(alpha: 0.55),
          ],
        ),
        border: Border.all(
          color: Colors.white.withValues(alpha: isDark ? 0.10 : 0.24),
        ),
        boxShadow: [
          BoxShadow(
            color: colors.primary.withValues(alpha: isDark ? 0.28 : 0.30),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Stack(
          fit: StackFit.expand,
          children: [
            // Spine highlight strip along the left edge.
            Align(
              alignment: Alignment.centerLeft,
              child: Container(
                width: 4,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.white.withValues(alpha: 0.35),
                      Colors.white.withValues(alpha: 0.08),
                    ],
                  ),
                ),
              ),
            ),
            Center(
              child: Icon(
                book.format == BookFormat.epub
                    ? Icons.menu_book_rounded
                    : Icons.description_rounded,
                color: Colors.white,
                size: 24,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The book's translation type (ရသ or သုတ), read from the persisted
/// preference. Tapping it opens the same choices as the popup menu.
class _BookKindBadge extends StatelessWidget {
  final Book book;

  const _BookKindBadge({required this.book});

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final state = context.read<AppState>();
    return FutureBuilder<BookKind>(
      future: state.bookKindOf(book.id),
      builder: (context, snapshot) {
        final kind = snapshot.data ?? BookKind.fiction;
        return Tooltip(
          message:
              'Translation type: ${kind == BookKind.fiction ? 'ရသ (fiction)' : 'သုတ (non-fiction)'}',
          child: InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: () => _pickKind(context, state, kind),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: colors.tertiary.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                kind == BookKind.fiction ? 'ရသ' : 'သုတ',
                style: context.texts.labelSmall?.copyWith(
                  color: colors.tertiary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _pickKind(
    BuildContext context,
    AppState state,
    BookKind current,
  ) async {
    final kind = await showDialog<BookKind>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Book type'),
        children: [
          for (final k in BookKind.values)
            RadioListTile<BookKind>(
              value: k,
              groupValue: current,
              title: Text(
                k == BookKind.fiction ? 'ရသ · Fiction' : 'သုတ · Non-fiction',
              ),
              onChanged: (value) => Navigator.of(ctx).pop(value),
            ),
        ],
      ),
    );
    if (kind != null && kind != current) {
      await state.setBookKindFor(book, kind);
    }
  }
}

class _FormatBadge extends StatelessWidget {
  final BookFormat format;

  const _FormatBadge({required this.format});

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: colors.primary.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        format == BookFormat.epub ? 'EPUB' : 'TXT',
        style: context.texts.labelSmall?.copyWith(
          color: colors.primary,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.5,
        ),
      ),
    );
  }
}
