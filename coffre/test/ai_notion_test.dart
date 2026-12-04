import 'dart:convert';

import 'package:coffre/data/app_settings.dart';
import 'package:coffre/data/database.dart';
import 'package:coffre/data/enums.dart';
import 'package:coffre/services/ai/ai_assistant.dart';
import 'package:coffre/services/ai/ai_engine.dart';
import 'package:coffre/services/ai/claude_client.dart';
import 'package:coffre/services/ai/gemini_client.dart';
import 'package:coffre/services/notion_import.dart';
import 'package:coffre/services/notion_schedule.dart';
import 'package:coffre/services/notion_service.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:intl/date_symbol_data_local.dart';

Item _item({
  String content = 'Rappeler Mme Dupont pour le dossier AF',
  DateTime? at,
}) => Item(
  id: 1,
  kind: ItemKind.task,
  status: ItemStatus.todo,
  priority: ItemPriority.high,
  content: content,
  tags: const ['cpas'],
  remindAt: at,
  context: 'Travail',
  inbox: true,
  preAlert: false,
  recurrence: Recurrence.none,
  searchText: '',
  createdAt: DateTime(2026, 9, 28),
  updatedAt: DateTime(2026, 9, 28),
);

class _FakeEngine implements AiEngine {
  String? system;
  String? prompt;
  String? effort;
  bool light = false;
  int calls = 0;

  @override
  Future<String> complete({
    required String system,
    required String prompt,
    String effort = 'low',
    bool light = false,
  }) async {
    calls++;
    this.light = light;
    this.system = system;
    this.prompt = prompt;
    this.effort = effort;
    return 'ok';
  }
}

void main() {
  group('Claude', () {
    test(
      'requête : modèle, repli serveur, en-têtes, et données masquées',
      () async {
        late http.Request sent;
        final client = ClaudeClient(
          () async => 'sk-test',
          client: MockClient((request) async {
            sent = request;
            return http.Response(
              jsonEncode({
                'stop_reason': 'end_turn',
                'content': [
                  {'type': 'text', 'text': '- Appeler [PERSONNE 1] demain'},
                ],
              }),
              200,
            );
          }),
        );
        final db = AppDatabase(NativeDatabase.memory());
        final settings = AppSettings(db);
        await settings.setAiProvider(AiProvider.claude);
        final assistant = AiAssistant(client, _FakeEngine(), settings);

        final answer = await assistant.run(AiAction.steps, _item());

        final body = jsonDecode(sent.body) as Map<String, dynamic>;
        expect(body['model'], 'claude-opus-5');
        expect(body['fallbacks'], 'default');
        expect(body['output_config'], {'effort': 'medium'});
        expect(sent.headers['x-api-key'], 'sk-test');
        expect(sent.headers['anthropic-version'], '2023-06-01');
        expect(
          sent.headers['anthropic-beta'],
          'server-side-fallback-2026-07-01',
        );
        // Le nom n'est jamais envoyé, mais revient dans la réponse.
        expect(sent.body, isNot(contains('Dupont')));
        expect(answer, '- Appeler Mme Dupont demain');
        expect(AiAssistant.parseSteps(answer), ['Appeler Mme Dupont demain']);
        await db.close();
      },
    );

    test('refus, clé invalide, texte seulement', () {
      expect(
        () => ClaudeClient.parse(
          200,
          jsonEncode({'stop_reason': 'refusal', 'content': []}),
        ),
        throwsA(isA<AiException>()),
      );
      expect(
        () => ClaudeClient.parse(
          401,
          jsonEncode({
            'error': {'message': 'invalid x-api-key'},
          }),
        ),
        throwsA(predicate((e) => '$e'.contains('Clé API refusée'))),
      );
      final text = ClaudeClient.parse(
        200,
        jsonEncode({
          'stop_reason': 'end_turn',
          'content': [
            {'type': 'thinking', 'thinking': ''},
            {'type': 'text', 'text': 'Bonjour'},
          ],
        }),
      );
      expect(text, 'Bonjour');
    });

    test('sans clé : message clair', () async {
      final client = ClaudeClient(() async => null);
      expect(
        () => client.complete(system: 's', prompt: 'p'),
        throwsA(predicate((e) => '$e'.contains('clé API'))),
      );
    });
  });

  group('Notion', () {
    test('bases partagées : titre et propriétés détectés', () async {
      final notion = NotionService(
        () async => 'ntn_test',
        client: MockClient((request) async {
          expect(request.headers['Notion-Version'], '2025-09-03');
          expect(jsonDecode(request.body)['filter'], {
            'property': 'object',
            'value': 'data_source',
          });
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'results': [
                  {
                    'object': 'data_source',
                    'id': 'ds-1',
                    'title': [
                      {'plain_text': 'Tâches SAFA'},
                    ],
                    'properties': {
                      'Nom': {'type': 'title'},
                      'Échéance': {'type': 'date'},
                    },
                  },
                ],
              }),
            ),
            200,
          );
        }),
      );
      final targets = await notion.listTargets();
      expect(targets.single.name, 'Tâches SAFA');
      expect(targets.single.titleProp, 'Nom');
      expect(targets.single.dateProp, 'Échéance');
    });

    test('page créée dans la source de données, avec date', () {
      const target = NotionTarget(
        id: 'ds-1',
        name: 'x',
        titleProp: 'Nom',
        dateProp: 'Échéance',
      );
      final body = NotionService.pageBody(
        target,
        _item(
          content: 'Préparer réunion\nOrdre du jour',
          at: DateTime(2026, 9, 29, 9),
        ),
      );
      expect(body['parent'], {
        'type': 'data_source_id',
        'data_source_id': 'ds-1',
      });
      final props = body['properties'] as Map;
      expect(
        ((props['Nom'] as Map)['title'] as List).single['text']['content'],
        'Préparer réunion',
      );
      expect(
        ((props['Échéance'] as Map)['date'] as Map)['start'],
        startsWith('2026-09-29T09:00:00'),
      );
      expect((body['children'] as List).length, 2);
    });

    test('erreur 404 expliquée', () async {
      final notion = NotionService(
        () async => 'ntn_test',
        client: MockClient(
          (_) async => http.Response(jsonEncode({'message': 'not found'}), 404),
        ),
      );
      expect(
        notion.listTargets(),
        throwsA(predicate((e) => '$e'.contains('partage-la'))),
      );
    });
  });

  group('Gemini', () {
    test('requête, en-têtes, masquage et réponse', () async {
      late http.Request sent;
      final client = GeminiClient(
        () async => 'AIza-test',
        client: MockClient((request) async {
          sent = request;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'candidates': [
                  {
                    'finishReason': 'STOP',
                    'content': {
                      'parts': [
                        {'text': 'réflexion', 'thought': true},
                        {'text': '- Appeler [PERSONNE 1] '},
                        {'text': 'demain'},
                      ],
                    },
                  },
                ],
              }),
            ),
            200,
          );
        }),
      );
      final db = AppDatabase(NativeDatabase.memory());
      final settings = AppSettings(db);
      await settings.load();
      final claude = _FakeEngine();
      final assistant = AiAssistant(claude, client, settings);

      expect(settings.aiProvider, AiProvider.gemini);
      final answer = await assistant.run(AiAction.steps, _item());

      expect(claude.calls, 0);
      expect(
        sent.url.toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-flash-latest:generateContent',
      );
      expect(sent.headers['x-goog-api-key'], 'AIza-test');
      final body = jsonDecode(sent.body) as Map<String, dynamic>;
      expect(
        ((body['systemInstruction'] as Map)['parts'] as List).single['text'],
        contains('[PERSONNE 1]'),
      );
      expect(sent.body, isNot(contains('Dupont')));
      expect(answer, '- Appeler Mme Dupont demain');
      await db.close();
    });

    test('modèle retiré : repli sur le suivant', () async {
      final urls = <String>[];
      final client = GeminiClient(
        () async => 'k',
        client: MockClient((request) async {
          urls.add(request.url.pathSegments.last);
          if (urls.length == 1) {
            return http.Response(
              '{"error":{"code":404,"message":"not found"}}',
              404,
            );
          }
          return http.Response(
            '{"candidates":[{"finishReason":"MAX_TOKENS","content":{"parts":[{"text":"OK"}]}}]}',
            200,
          );
        }),
      );
      expect(await client.complete(system: 's', prompt: 'p'), 'OK…');
      expect(urls, [
        'gemini-flash-latest:generateContent',
        'gemini-2.5-flash:generateContent',
      ]);
    });

    test('erreurs traduites', () {
      expect(
        () => GeminiClient.parse(
          400,
          '{"error":{"code":400,"message":"API key not valid.","status":"INVALID_ARGUMENT",'
          '"details":[{"reason":"API_KEY_INVALID"}]}}',
        ),
        throwsA(predicate((e) => '$e'.contains('Clé API refusée'))),
      );
      expect(
        () => GeminiClient.parse(429, '{"error":{"code":429}}'),
        throwsA(predicate((e) => '$e'.contains('Quota gratuit'))),
      );
      expect(
        () => GeminiClient.parse(
          200,
          '{"promptFeedback":{"blockReason":"SAFETY"}}',
        ),
        throwsA(predicate((e) => '$e'.contains('bloqué'))),
      );
      expect(
        () => GeminiClient.parse(
          200,
          '{"candidates":[{"finishReason":"SAFETY","content":{"parts":[]}}]}',
        ),
        throwsA(predicate((e) => '$e'.contains('bloqué'))),
      );
    });

    test('sans clé : message clair', () {
      expect(
        () => GeminiClient(() async => null).complete(system: 's', prompt: 'p'),
        throwsA(predicate((e) => '$e'.contains('clé API Gemini'))),
      );
    });
  });

  group('Import Notion', () {
    Map<String, Object?> page(
      String id,
      String title, {
      Map<String, Object?> props = const {},
    }) => {
      'object': 'page',
      'url': 'https://www.notion.so/$id',
      'in_trash': false,
      'properties': {
        'Nom': {
          'type': 'title',
          'title': [
            {'plain_text': title},
          ],
        },
        ...props,
      },
    };

    test('statut, case, date, priorité, négation', () {
      const complete = {'opt-done'};
      Map<String, Object?> status(String id, String name) => {
        'type': 'status',
        'status': {'id': id, 'name': name},
      };
      final done = NotionService.taskFrom(
        page('a', 'Clôturer', props: {'Statut': status('opt-done', 'Livré')}),
        complete,
      )!;
      expect(done.done, isTrue);
      final doing = NotionService.taskFrom(
        page('b', 'Rapport', props: {'Statut': status('x', 'En cours')}),
        complete,
      )!;
      expect((doing.done, doing.doing), (false, true));
      final notDone = NotionService.taskFrom(
        page('c', 'Appel', props: {'Statut': status('y', 'Pas fait')}),
        complete,
      )!;
      expect(notDone.done, isFalse);
      final checked = NotionService.taskFrom(
        page(
          'd',
          'Courrier',
          props: {
            'Fait': {'type': 'checkbox', 'checkbox': true},
            'Urgent': {'type': 'checkbox', 'checkbox': false},
          },
        ),
        complete,
      )!;
      expect(checked.done, isTrue);
      final dated = NotionService.taskFrom(
        page(
          'e',
          'Réunion CPAS',
          props: {
            'Échéance': {
              'type': 'date',
              'date': {'start': '2026-10-02'},
            },
            'Priorité': {
              'type': 'select',
              'select': {'name': 'Haute'},
            },
            'Notes': {
              'type': 'rich_text',
              'rich_text': [
                {'plain_text': 'Salle 2'},
              ],
            },
          },
        ),
        complete,
      )!;
      expect(dated.due, DateTime(2026, 10, 2, 9));
      expect(dated.priority, ItemPriority.high);
      expect(dated.note, 'Salle 2');
      expect(
        NotionService.parseDate('2026-10-02T14:30:00.000+00:00'),
        DateTime.utc(2026, 10, 2, 14, 30).toLocal(),
      );
    });

    test('import : pagination, terminées ignorées, sans doublon', () async {
      final calls = <String>[];
      final notion = NotionService(
        () async => 'ntn_test',
        client: MockClient((request) async {
          calls.add('${request.method} ${request.url.path}');
          if (request.method == 'GET') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'properties': {
                    'Statut': {
                      'type': 'status',
                      'status': {
                        'groups': [
                          {
                            'name': 'Complete',
                            'option_ids': ['opt-done'],
                          },
                        ],
                      },
                    },
                  },
                }),
              ),
              200,
            );
          }
          final cursor =
              (jsonDecode(request.body) as Map)['start_cursor'] as String?;
          final results = cursor == null
              ? [
                  page(
                    '1',
                    'Appeler Mme Dupont',
                    props: {
                      'Statut': {
                        'type': 'status',
                        'status': {'id': 'o1', 'name': 'En cours'},
                      },
                      'Date': {
                        'type': 'date',
                        'date': {'start': '2026-10-02T10:00:00.000+02:00'},
                      },
                    },
                  ),
                  page(
                    '2',
                    'Dossier clos',
                    props: {
                      'Statut': {
                        'type': 'status',
                        'status': {'id': 'opt-done', 'name': 'Archivé'},
                      },
                    },
                  ),
                ]
              : [page('3', 'Déjà envoyé depuis Coffre')];
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'results': results,
                'has_more': cursor == null,
                'next_cursor': cursor == null ? 'c2' : null,
              }),
            ),
            200,
          );
        }),
      );
      final db = AppDatabase(NativeDatabase.memory());
      await db.createItem(
        kind: ItemKind.note,
        content: 'Déjà envoyé depuis Coffre',
        notionUrl: 'https://www.notion.so/3',
      );
      const target = NotionTarget(id: 'ds1', name: 'Tâches', titleProp: 'Nom');

      final first = await importNotionTasks(db, notion, target);
      expect(calls, [
        'GET /v1/data_sources/ds1',
        'POST /v1/data_sources/ds1/query',
        'POST /v1/data_sources/ds1/query',
      ]);
      expect((first.added.length, first.existing, first.done), (1, 1, 1));
      final item = first.added.single;
      expect(item.content, 'Appeler Mme Dupont');
      expect(item.status, ItemStatus.doing);
      expect(item.tags, ['notion']);
      expect(item.inbox, isFalse); // déjà triée dans Notion
      expect(
        item.remindAt!.isAtSameMomentAs(DateTime.utc(2026, 10, 2, 8)),
        isTrue,
      );
      expect(item.notionUrl, 'https://www.notion.so/1');

      final again = await importNotionTasks(db, notion, target);
      expect((again.added.length, again.existing), (0, 2));
      await db.close();
    });

    test(
      'Todos pro (Grokbot) : P1/P2, Contexte, Bloqué, contenu, fermeture',
      () async {
        Map<String, Object?> todo(
          String id,
          String title,
          String statut, {
          String priorite = 'P2',
          String contexte = 'Réunion',
          String? echeance,
        }) => {
          'object': 'page',
          'id': id,
          'url': 'https://www.notion.so/$title-$id'.replaceAll(' ', '-'),
          'properties': {
            'Tâche': {
              'type': 'title',
              'title': [
                {'plain_text': title},
              ],
            },
            'Statut': {
              'type': 'select',
              'select': {'name': statut},
            },
            'Priorité': {
              'type': 'select',
              'select': {'name': priorite},
            },
            'Contexte': {
              'type': 'select',
              'select': {'name': contexte},
            },
            'Notes': {
              'type': 'rich_text',
              'rich_text': [
                {'plain_text': 'Transports TSA, restructuration SAFA'},
              ],
            },
            'Échéance': {
              'type': 'date',
              'date': echeance == null ? null : {'start': echeance},
            },
            'Récurrente': {'type': 'checkbox', 'checkbox': true},
          },
        };
        const a = '3ea7e7c722f38036b9aacc43b7e9b135';
        const b = '3e37e7c722f3811a8407cfab08201814';
        const c = '3e17e7c722f381c3bc0df19009ebd81d';
        var closedInNotion = false;
        final notion = NotionService(
          () async => 'ntn_test',
          client: MockClient((request) async {
            final path = request.url.path;
            Object body;
            if (path.endsWith('/query')) {
              body = {
                'results': [
                  todo(
                    a,
                    'Réunion DG 29-09',
                    'À faire',
                    echeance: '2026-10-06',
                  ),
                  todo(
                    b,
                    'Suite réunion DG',
                    'Bloqué',
                    priorite: 'P1',
                    contexte: 'Suivi',
                  ),
                  todo(
                    c,
                    'Boîtes jaunes',
                    closedInNotion ? 'Fait' : 'En cours',
                  ),
                ],
                'has_more': false,
              };
            } else if (path.contains('/blocks/')) {
              body = {
                'results': [
                  {
                    'type': 'heading_2',
                    'heading_2': {
                      'rich_text': [
                        {'plain_text': 'Sujets'},
                      ],
                    },
                  },
                  {
                    'type': 'bulleted_list_item',
                    'bulleted_list_item': {
                      'rich_text': [
                        {'plain_text': 'Subvention APE'},
                      ],
                    },
                  },
                ],
              };
            } else {
              body = {'properties': {}};
            }
            return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
          }),
        );
        final db = AppDatabase(NativeDatabase.memory());
        const target = NotionTarget(
          id: 'ds',
          name: 'Todos pro',
          titleProp: 'Tâche',
          dateProp: 'Échéance',
        );

        final first = await importNotionTasks(
          db,
          notion,
          target,
          context: 'Travail',
        );
        expect(first.added.length, 3); // « Récurrente » cochée ≠ terminée
        final dg = first.added.firstWhere(
          (i) => i.content.startsWith('Réunion DG'),
        );
        expect(
          dg.content,
          'Réunion DG 29-09\nTransports TSA, restructuration SAFA\nSujets\n- Subvention APE',
        );
        expect(dg.priority, ItemPriority.normal);
        expect(dg.tags, ['notion', 'réunion']);
        expect(dg.context, 'Travail');
        expect(dg.inbox, isFalse);
        expect(dg.remindAt, DateTime(2026, 10, 6, 9));
        final suite = first.added.firstWhere(
          (i) => i.content.startsWith('Suite'),
        );
        expect(suite.priority, ItemPriority.high);
        expect(suite.tags, ['notion', 'bloqué', 'suivi']);
        expect(suite.context, 'Travail'); // Suivi (Grok) → Travail
        expect(first.added.last.status, ItemStatus.doing);

        // Passée à « Fait » dans Notion → fermée dans Coffre.
        closedInNotion = true;
        final second = await importNotionTasks(db, notion, target);
        expect(second.added, isEmpty);
        expect(second.closed.single.content, startsWith('Boîtes jaunes'));
        expect(second.closed.single.status, ItemStatus.done);
        await db.close();
      },
    );

    test('Coffre → Notion : quelle propriété passer à « Fait »', () {
      expect(
        NotionService.pageIdFromUrl(
          'https://www.notion.so/Cafe-3ea7e7c722f38036b9aacc43b7e9b135?pvs=4',
        ),
        '3ea7e7c722f38036b9aacc43b7e9b135',
      );
      // Liste « Statut » (Todos pro).
      expect(
        NotionService.doneUpdate(
          {
            'Priorité': {'type': 'select'},
            'Statut': {'type': 'select'},
            'Récurrente': {'type': 'checkbox'},
          },
          {
            'properties': {
              'Statut': {
                'select': {
                  'options': [
                    {'name': 'À faire'},
                    {'name': 'Bloqué'},
                    {'name': 'Fait'},
                  ],
                },
              },
            },
          },
        ),
        {
          'Statut': {
            'select': {'name': 'Fait'},
          },
        },
      );
      // Propriété « statut » native : groupe Complete.
      expect(
        NotionService.doneUpdate(
          {
            'État': {'type': 'status'},
          },
          {
            'properties': {
              'État': {
                'status': {
                  'options': [
                    {'id': 'a', 'name': 'Pas commencée'},
                    {'id': 'b', 'name': 'Livré'},
                  ],
                  'groups': [
                    {
                      'name': 'Complete',
                      'option_ids': ['b'],
                    },
                  ],
                },
              },
            },
          },
        ),
        {
          'État': {
            'status': {'name': 'Livré'},
          },
        },
      );
      expect(
        NotionService.doneUpdate({
          'Nom': {'type': 'title'},
        }, const {}),
        isNull,
      );
    });
  });

  group('Import programmé', () {
    test('créneaux 7 h 30 et 13 h', () {
      expect(
        nextNotionSync(DateTime(2026, 10, 20, 6)),
        DateTime(2026, 10, 20, 7, 30),
      );
      expect(
        nextNotionSync(DateTime(2026, 10, 20, 7, 30)),
        DateTime(2026, 10, 20, 13),
      );
      expect(
        nextNotionSync(DateTime(2026, 10, 20, 15)),
        DateTime(2026, 10, 21, 7, 30),
      );
      expect(
        nextNotionSync(DateTime(2026, 10, 31, 23)),
        DateTime(2026, 11, 1, 7, 30),
      );
    });

    test('brief IA : moteur choisi, données masquées', () async {
      await initializeDateFormatting('fr');
      final db = AppDatabase(NativeDatabase.memory());
      final settings = AppSettings(db);
      await settings.load();
      final gemini = _FakeEngine();
      final assistant = AiAssistant(_FakeEngine(), gemini, settings);
      await assistant.digest([_item()], DateTime(2026, 10, 20, 7, 30));
      expect(gemini.system, contains('3 lignes'));
      expect(gemini.prompt, contains('[PERSONNE 1]'));
      expect(gemini.prompt, isNot(contains('Dupont')));
      await db.close();
    });
  });
}
