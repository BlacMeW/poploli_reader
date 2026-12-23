import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../services/glossary.dart';
import '../services/glossary_suggest.dart';
import '../state/app_state.dart';

/// Body of the "Glossary" bottom sheet in the reader: lists the current
/// book's masked-term entries and lets the user add, edit and delete them.
///
/// Saving goes through [AppState.saveGlossary], which persists the glossary
/// per book and mixes a signature of it into the translation cache keys, so
/// edits invalidate cached translations automatically.
class GlossarySheet extends StatefulWidget {
  const GlossarySheet({super.key});

  @override
  State<GlossarySheet> createState() => _GlossarySheetState();
}

class _GlossarySheetState extends State<GlossarySheet> {
  Future<void> _save(Glossary g) =>
      context.read<AppState>().saveGlossary(g);

  Future<void> _addOrEdit({GlossaryEntry? existing, int? index}) async {
    final entry = await showDialog<GlossaryEntry>(
      context: context,
      builder: (_) => _EntryDialog(initial: existing),
    );
    if (entry == null || !mounted) return;
    final g = context.read<AppState>().glossary;
    final entries = List<GlossaryEntry>.of(g.entries);
    if (index != null) {
      entries[index] = entry;
    } else {
      entries.add(entry);
    }
    await _save(Glossary(entries));
  }

  Future<void> _deleteAt(int index) async {
    final g = context.read<AppState>().glossary;
    final entries = List<GlossaryEntry>.of(g.entries)..removeAt(index);
    await _save(Glossary(entries));
  }

  /// Shows auto-suggested candidates from the open chapter and appends the
  /// tapped one as a new glossary entry with just its source term filled in.
  Future<void> _openSuggestions() async {
    final suggestions = context.read<AppState>().glossarySuggestions();
    if (suggestions.isEmpty || !mounted) return;
    final sel = await showDialog<GlossarySuggestion>(
      context: context,
      builder: (_) => _SuggestDialog(suggestions: suggestions),
    );
    if (sel == null || !mounted) return;
    final g = context.read<AppState>().glossary;
    final entries = List<GlossaryEntry>.of(g.entries)
      ..add(GlossaryEntry(source: sel.source, target: sel.source));
    await _save(Glossary(entries));
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final texts = context.texts;
    final entries = context.watch<AppState>().glossary.entries;
    // Cheap: scans the current chapter's translated paragraphs only.
    final suggestions = context.watch<AppState>().glossarySuggestions();
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SheetHandle(),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
              child: Row(
                children: [
                  Text('Glossary', style: texts.titleLarge),
                  const SizedBox(width: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: colors.primaryContainer.withValues(alpha: 0.4),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '${entries.length} terms',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: colors.onPrimaryContainer,
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (suggestions.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: TextButton.icon(
                        onPressed: _openSuggestions,
                        icon: const Icon(Icons.auto_awesome_rounded, size: 16),
                        label: Text('Suggest (${suggestions.length})'),
                      ),
                    ),
                  FilledButton.tonalIcon(
                    onPressed: () => _addOrEdit(),
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('Add term'),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            const SizedBox(height: 6),
            if (entries.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 18, 8, 24),
                child: Column(
                  children: [
                    Icon(
                      Icons.menu_book_rounded,
                      size: 34,
                      color: colors.onSurfaceVariant.withValues(alpha: 0.6),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'Names and terms you add here stay exactly as you '
                      'wrote them: they are hidden from the model and put '
                      'back after translation.',
                      textAlign: TextAlign.center,
                      style: texts.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: entries.length,
                  itemBuilder: (context, i) {
                    final e = entries[i];
                    return ListTile(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      leading: Container(
                        width: 34,
                        height: 34,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: colors.primaryContainer.withValues(alpha: 0.4),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.translate_rounded,
                          size: 16,
                          color: colors.onPrimaryContainer,
                        ),
                      ),
                      title: Text(
                        e.source,
                        style: texts.titleSmall,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        [
                          if (e.target.trim().isNotEmpty) e.target,
                          if (e.isRegex) 'regex',
                          if (e.caseSensitive) 'case sensitive',
                          if (!e.wholeWord) 'anywhere',
                          if (e.note.trim().isNotEmpty) e.note,
                        ].join(' \u00b7 '),
                        style: texts.bodySmall,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: IconButton(
                        tooltip: 'Delete term',
                        icon: const Icon(Icons.delete_outline_rounded),
                        onPressed: () => _deleteAt(i),
                      ),
                      onTap: () => _addOrEdit(existing: e, index: i),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Add/edit dialog for one glossary entry. Returns null when cancelled.
class _EntryDialog extends StatefulWidget {
  final GlossaryEntry? initial;

  const _EntryDialog({this.initial});

  @override
  State<_EntryDialog> createState() => _EntryDialogState();
}

class _EntryDialogState extends State<_EntryDialog> {
  late final TextEditingController _source =
      TextEditingController(text: widget.initial?.source ?? '');
  late final TextEditingController _target =
      TextEditingController(text: widget.initial?.target ?? '');
  late final TextEditingController _note =
      TextEditingController(text: widget.initial?.note ?? '');
  late bool _wholeWord = widget.initial?.wholeWord ?? true;
  late bool _caseSensitive = widget.initial?.caseSensitive ?? false;
  late bool _isRegex = widget.initial?.isRegex ?? false;

  @override
  void dispose() {
    _source.dispose();
    _target.dispose();
    _note.dispose();
    super.dispose();
  }

  void _submit() {
    final source = _source.text.trim();
    if (source.isEmpty) return;
    Navigator.pop(
      context,
      GlossaryEntry(
        source: source,
        target: _target.text.trim(),
        note: _note.text.trim(),
        wholeWord: _wholeWord,
        caseSensitive: _caseSensitive,
        isRegex: _isRegex,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final sourceValid = _source.text.trim().isNotEmpty;
    final regexValid = !_isRegex ||
        GlossaryEntry(
                source: _source.text.trim(),
                target: _target.text.trim(),
                isRegex: true,
        ).toRegExp() !=
            null;
    final canSave = sourceValid && regexValid;
    return AlertDialog(
      title: Text(widget.initial == null ? 'Add term' : 'Edit term'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              controller: _source,
              autofocus: true,
              decoration: InputDecoration(
                labelText: 'Source term',
                hintText: _isRegex ? 'Pattern, e.g. Dr\\.\\w+' : 'e.g. Poploli',
                errorText: !sourceValid
                    ? 'Required'
                    : (regexValid ? null : 'Invalid regex pattern'),
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _target,
              decoration: const InputDecoration(
                labelText: 'Fixed translation',
                hintText: 'What the model must always produce',
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _note,
              decoration: const InputDecoration(
                labelText: 'Note for the model (optional)',
              ),
            ),
            const SizedBox(height: 4),
            SwitchListTile(
              value: _wholeWord,
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('Whole word only'),
              subtitle: const Text('Do not mask inside longer words'),
              onChanged: (v) => setState(() => _wholeWord = v),
            ),
            SwitchListTile(
              value: _caseSensitive,
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('Case sensitive'),
              onChanged: (v) => setState(() => _caseSensitive = v),
            ),
            SwitchListTile(
              value: _isRegex,
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('Regular expression'),
              onChanged: (v) => setState(() => _isRegex = v),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(
            'Cancel',
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
        ),
        FilledButton(
          onPressed: canSave ? _submit : null,
          child: const Text('Save'),
        ),
      ],
    );
  }
}


/// Picker dialog listing auto-suggested glossary candidates from the open
/// chapter. Pops with the tapped [GlossarySuggestion], null when cancelled.
class _SuggestDialog extends StatelessWidget {
  final List<GlossarySuggestion> suggestions;

  const _SuggestDialog({required this.suggestions});

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final texts = context.texts;
    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.auto_awesome_rounded, size: 18, color: colors.primary),
          const SizedBox(width: 8),
          const Text('Suggested terms'),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      content: SizedBox(
        width: 360,
        child: ListView.separated(
          shrinkWrap: true,
          itemCount: suggestions.length,
          separatorBuilder: (_, _) => const Divider(height: 1),
          itemBuilder: (context, i) {
            final s = suggestions[i];
            return ListTile(
              dense: true,
              title: Text(
                s.source,
                style: texts.titleSmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: colors.primaryContainer.withValues(alpha: 0.4),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '${s.count}\u00d7',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: colors.onPrimaryContainer,
                  ),
                ),
              ),
              onTap: () => Navigator.pop(context, s),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
