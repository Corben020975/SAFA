import 'package:coffre/data/database.dart';
import 'package:coffre/data/enums.dart';
import 'package:coffre/ui/widgets/cleanup_sheet.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('archivage auto : 30 jours sans rappel ni modif, sauf Notion', () async {
    final db = AppDatabase(NativeDatabase.memory());
    final old = DateTime.now().subtract(const Duration(days: 40));
    Future<Item> aged(String c, {List<String> tags = const []}) async {
      final i = await db.createItem(
        kind: ItemKind.note,
        content: c,
        tags: tags,
      );
      await (db.update(db.items)..where((t) => t.id.equals(i.id))).write(
        ItemsCompanion(updatedAt: Value(old), createdAt: Value(old)),
      );
      return i;
    }

    final dormant = await aged('Vieille note');
    await aged('Tâche Notion', tags: ['notion']);
    await db.createItem(kind: ItemKind.note, content: 'Récente');

    expect(await db.archiveStale(), 1);
    final all = await db.allItems();
    expect(
      all.firstWhere((i) => i.id == dormant.id).status,
      ItemStatus.archived,
    );
    expect(all.where((i) => i.status == ItemStatus.archived), hasLength(1));
    // Archives : hors des listes ouvertes, comptées à part.
    final counts = await db.watchCounts().first;
    expect(counts[InboxFilter.archived], 1);
    expect(counts[InboxFilter.recent], 2);
    await db.close();
  });

  test('les imports Notion et Gmail sortent de l\'Inbox', () async {
    final db = AppDatabase(NativeDatabase.memory());
    await db.createItem(kind: ItemKind.task, content: 'N', tags: ['notion']);
    await db.createItem(kind: ItemKind.task, content: 'G', tags: ['gmail']);
    await db.createItem(kind: ItemKind.task, content: 'Moi');
    await db.clearImportedFromInbox();
    final inbox = await db.watchList(InboxFilter.inbox, SortMode.recent).first;
    expect([for (final i in inbox) i.content], ['Moi']);
    await db.close();
  });

  test('groupes par jour et retards de plus de 7 jours', () {
    final now = DateTime(2026, 12, 4, 10);
    expect(dayGroup(DateTime(2026, 12, 4, 8), now), 'Aujourd\'hui');
    expect(dayGroup(DateTime(2026, 12, 3, 23), now), 'Hier');
    expect(dayGroup(DateTime(2026, 11, 30), now), 'Cette semaine');
    expect(dayGroup(DateTime(2026, 11, 1), now), 'Avant');
  });
}
