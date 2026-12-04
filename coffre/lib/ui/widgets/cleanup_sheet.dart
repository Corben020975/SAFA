import 'package:flutter/material.dart';

import '../../core/app_services.dart';
import '../../data/database.dart';
import '../../data/enums.dart';
import '../item_actions.dart';
import '../theme.dart';
import 'focus_card.dart';

/// « Aujourd'hui », « Hier », « Cette semaine », « Avant ».
String dayGroup(DateTime at, DateTime now) {
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(at.year, at.month, at.day);
  final diff = today.difference(day).inDays;
  if (diff <= 0) return 'Aujourd\'hui';
  if (diff == 1) return 'Hier';
  if (diff < 7) return 'Cette semaine';
  return 'Avant';
}

/// Ouverts, avec un rappel dépassé depuis plus de 7 jours.
List<Item> staleItems(List<Item> open, DateTime now) {
  final limit = now.subtract(const Duration(days: 7));
  return [
    for (final i in open)
      if (i.status.isOpen && i.remindAt != null && i.remindAt!.isBefore(limit))
        i,
  ]..sort((a, b) => a.remindAt!.compareTo(b.remindAt!));
}

/// Grand ménage : tout est coché ; on clôt ou on archive en un geste.
Future<void> showCleanup(BuildContext context, List<Item> stale) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _CleanupSheet(stale: stale),
    );

class _CleanupSheet extends StatefulWidget {
  const _CleanupSheet({required this.stale});
  final List<Item> stale;

  @override
  State<_CleanupSheet> createState() => _CleanupSheetState();
}

class _CleanupSheetState extends State<_CleanupSheet> {
  late final Set<int> _selected = {for (final i in widget.stale) i.id};
  final _now = DateTime.now();

  Future<void> _apply(ItemStatus status) async {
    final s = AppScope.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final ids = _selected.toList();
    await s.db.setStatusMany(ids, status);
    for (final id in ids) {
      final item = await s.db.getItem(id);
      if (item != null) await s.notifications.schedule(item);
    }
    if (!mounted) return;
    Navigator.pop(context);
    final n = ids.length;
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          status == ItemStatus.done
              ? '$n élément${n > 1 ? 's' : ''} marqué${n > 1 ? 's' : ''} fait${n > 1 ? 's' : ''}'
              : '$n élément${n > 1 ? 's' : ''} rangé${n > 1 ? 's' : ''} dans Archives',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    final theme = Theme.of(context);
    final n = _selected.length;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      maxChildSize: 0.95,
      builder: (context, controller) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 4, 22, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text('Grand ménage', style: displayStyle(context, 24)),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    n == widget.stale.length
                        ? _selected.clear()
                        : _selected.addAll([
                            for (final i in widget.stale) i.id,
                          ]);
                  }),
                  child: Text(
                    n == widget.stale.length ? 'Tout décocher' : 'Tout cocher',
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 8),
            child: Text(
              'En retard depuis plus de 7 jours. Décoche ce que tu veux garder, '
              'puis marque le reste comme fait ou range-le dans Archives '
              '(toujours retrouvable par la recherche).',
              style: theme.textTheme.bodyMedium?.copyWith(color: p.muted),
            ),
          ),
          Expanded(
            child: ListView.builder(
              controller: controller,
              itemCount: widget.stale.length,
              itemBuilder: (context, index) {
                final item = widget.stale[index];
                return CheckboxListTile(
                  value: _selected.contains(item.id),
                  onChanged: (v) => setState(() {
                    v == true
                        ? _selected.add(item.id)
                        : _selected.remove(item.id);
                  }),
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    item.content.trim().split('\n').first,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    [?itemWhen(item, _now), ?itemSource(item)].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: n == 0
                          ? null
                          : () => _apply(ItemStatus.archived),
                      child: Text('Archiver ($n)'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      onPressed: n == 0 ? null : () => _apply(ItemStatus.done),
                      child: Text('Fait ($n)'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
