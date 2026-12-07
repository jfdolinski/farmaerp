import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/table_layouts.dart';
import 'package:farmaerp_pdv/ui/pdv_report.dart';
import 'package:farmaerp_pdv/ui/table_layout.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Colunas das consultas escolhidas por usuário: quais aparecem e em que ordem. Ficam no banco local,
/// sobem pela outbox e descem com os dados do usuário (vale a mais nova).
List<List<String>>? layoutOf(LocalDatabase database, String user, String key) {
  final saved = database.tableLayout(user, key);
  return saved == null ? null : [saved.shown, saved.hidden];
}

void main() {
  const ana = '019a0000-0000-7000-8000-0000000000a1';
  const bia = '019a0000-0000-7000-8000-0000000000b2';
  const columns = ['Código', 'Data e hora', 'Cliente', 'Total', 'Caixa'];

  group('escolha', () {
    test('código da coluna tirado do nome: sem acento, minúsculas e _', () {
      expect(columnCode('Data e hora'), 'data_e_hora');
      expect(columnCode('Código'), 'codigo');
      expect(columnCode('Nº doc.'), 'n_doc');
      expect(columnCode('Qtd.'), 'qtd');
    });

    test('mostradas na ordem escolhida; escondidas fora; coluna nova no fim; tudo escondido volta ao padrão', () {
      expect(TableLayout.standard.visible(columns), [0, 1, 2, 3, 4]);
      const chosen = TableLayout(shown: ['total', 'codigo'], hidden: ['data_e_hora', 'cliente']);
      // "Caixa" não estava em nenhuma lista (nova): aparece no fim.
      expect(chosen.visible(columns), [3, 0, 4]);
      // Coluna da escolha que não existe mais é ignorada.
      expect(const TableLayout(shown: ['sumiu', 'cliente'], hidden: ['codigo', 'data_e_hora', 'total', 'caixa']).visible(columns), [2]);
      expect(const TableLayout(shown: ['sumiu'], hidden: ['codigo', 'data_e_hora', 'cliente', 'total', 'caixa']).visible(columns), [0, 1, 2, 3, 4]);
    });
  });

  group('banco local', () {
    late LocalDatabase database;
    setUp(() => database = LocalDatabase.inMemory());
    tearDown(() => database.close());

    List<Map<String, Object?>> outbox() =>
        database.nextOutboxBatch().where((item) => item.kind == 'table_layout').map((item) => item.payload).toList();
    PullItem user(String id, Map<String, Object?> layouts) => PullItem(type: 'user', id: id, data: {
          'code': 3,
          'name': 'Operadora',
          'is_admin': false,
          'roles': const [],
          'permissions': const [],
          'limits': const {},
          'table_layouts': layouts,
        });
    void pull(List<PullItem> items) => database.applyPage(PullPage(format: 1, until: '10', items: items), now: DateTime(2026));

    test('escolha feita aqui vale na hora, por pessoa e por tabela, e sobe pela outbox', () {
      expect(database.tableLayout(ana, 'sales.list'), isNull);
      database.saveTableLayout(ana, 'sales.list', shown: ['total', 'codigo'], hidden: ['caixa'], now: DateTime.utc(2026, 12, 7, 10));
      expect(layoutOf(database, ana, 'sales.list'), [['total', 'codigo'], ['caixa']]);
      expect(database.tableLayout(bia, 'sales.list'), isNull);
      expect(database.tableLayout(ana, 'sales.items'), isNull);
      expect(outbox(), [
        {'user_id': ana, 'table_key': 'sales.list', 'shown': ['total', 'codigo'], 'hidden': ['caixa'], 'changed_at': '2026-12-07T10:00:00.000Z'},
      ]);
      // De novo: substitui aqui e sobe outra vez.
      database.saveTableLayout(ana, 'sales.list', shown: const [], hidden: const [], now: DateTime.utc(2026, 12, 7, 11));
      expect(layoutOf(database, ana, 'sales.list'), [const <String>[], const <String>[]]);
      expect(outbox(), hasLength(2));
    });

    test('descida: a escolha da central entra; a feita aqui depois não volta atrás; pessoa que sai leva as escolhas', () {
      pull([
        user(ana, {
          'sales.list': {'shown': ['cliente'], 'hidden': ['codigo'], 'changed_at': '2026-12-07T09:00:00.000Z'},
          'ruim': {'shown': 'cliente', 'hidden': [], 'changed_at': '2026-12-07T09:00:00.000Z'},
        }),
      ]);
      expect(layoutOf(database, ana, 'sales.list'), [['cliente'], ['codigo']]);
      expect(database.tableLayout(ana, 'ruim'), isNull);
      // Feita aqui depois (ainda não enviada): a descida com a antiga não desfaz.
      database.saveTableLayout(ana, 'sales.list', shown: ['total'], hidden: const [], now: DateTime.utc(2026, 12, 7, 10));
      pull([
        user(ana, {
          'sales.list': {'shown': ['cliente'], 'hidden': ['codigo'], 'changed_at': '2026-12-07T09:00:00.000Z'},
        }),
      ]);
      expect(layoutOf(database, ana, 'sales.list'), [['total'], const <String>[]]);
      // Mais nova feita em outro caixa: entra.
      pull([
        user(ana, {
          'sales.list': {'shown': ['caixa', 'total'], 'hidden': const [], 'changed_at': '2026-12-07T12:00:00.000Z'},
        }),
      ]);
      expect(layoutOf(database, ana, 'sales.list'), [['caixa', 'total'], const <String>[]]);
      // A pessoa saiu da filial: as escolhas dela saem junto.
      pull([const PullItem(type: 'user', id: ana)]);
      expect(database.tableLayout(ana, 'sales.list'), isNull);
    });

    test('guarda da pessoa no PDV: sem ninguém não há escolha; troca de pessoa redesenha', () {
      final changes = ValueNotifier<String?>(null);
      final store = PosTableLayouts.of(changes: changes, person: () => changes.value, database: database, clock: () => DateTime.utc(2026, 12, 7));
      addTearDown(store.dispose);
      var redraws = 0;
      store.addListener(() => redraws += 1);
      expect(store.available, isFalse);
      store.save('sales.list', const TableLayout(shown: ['total'], hidden: []));
      expect(outbox(), isEmpty);
      changes.value = ana;
      expect(redraws, 1);
      expect(store.available, isTrue);
      store.save('sales.list', const TableLayout(shown: ['total'], hidden: ['codigo']));
      expect(redraws, 2);
      expect(store.read('sales.list').shown, ['total']);
      changes.value = bia;
      expect(store.read('sales.list').isStandard, isTrue);
    });
  });

  group('tela', () {
    late LocalDatabase database;
    late ValueNotifier<String?> person;
    late PosTableLayouts store;
    setUp(() {
      database = LocalDatabase.inMemory();
      person = ValueNotifier<String?>(ana);
      store = PosTableLayouts.of(changes: person, person: () => person.value, database: database, clock: () => DateTime.utc(2026, 12, 7));
    });
    tearDown(() {
      store.dispose();
      database.close();
    });

    Future<void> show(WidgetTester tester, {String? layoutKey = 'sales.list'}) async {
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        builder: (context, child) => PdvTableLayouts(store: store, child: child!),
        home: Scaffold(
          body: SingleChildScrollView(
            child: PdvTable(
              key: const Key('t'),
              title: 'Vendas',
              empty: 'Nada',
              columns: columns,
              layoutKey: layoutKey,
              rowKeys: const [Key('row-1')],
              rows: const [
                ['1-000001', '07/12/2026 10:00', 'Maria', 'R\$ 10,00', 'Este caixa'],
              ],
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    List<String> headers(WidgetTester tester) =>
        tester.widget<DataTable>(find.byType(DataTable)).columns.map((c) => (c.label as Text).data!).toList();

    testWidgets('botão Colunas: esconder, mudar a ordem e salvar; vale na hora e fica guardado para a pessoa', (tester) async {
      await show(tester);
      expect(headers(tester), ['CÓDIGO', 'DATA E HORA', 'CLIENTE', 'TOTAL', 'CAIXA']);
      await tester.tap(find.byKey(const Key('pdv-table-columns-sales.list')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('table-layout-dialog')), findsOneWidget);
      await tester.tap(find.byKey(const Key('table-layout-check-data_e_hora')));
      await tester.tap(find.byKey(const Key('table-layout-up-total')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('table-layout-up-total')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('table-layout-save')));
      await tester.pumpAndSettle();
      expect(headers(tester), ['CÓDIGO', 'TOTAL', 'CLIENTE', 'CAIXA']);
      // A chave da linha fica na primeira coluna mostrada.
      expect(find.byKey(const Key('row-1')), findsOneWidget);
      expect(layoutOf(database, ana, 'sales.list'), [['codigo', 'total', 'cliente', 'caixa'], ['data_e_hora']]);
      // Outra pessoa entra: vê o padrão.
      person.value = bia;
      await tester.pumpAndSettle();
      expect(headers(tester), ['CÓDIGO', 'DATA E HORA', 'CLIENTE', 'TOTAL', 'CAIXA']);
    });

    testWidgets('ao menos uma coluna; voltar ao padrão; fechar sem salvar não muda nada', (tester) async {
      await show(tester);
      await tester.tap(find.byKey(const Key('pdv-table-columns-sales.list')));
      await tester.pumpAndSettle();
      for (final code in ['codigo', 'data_e_hora', 'cliente', 'total', 'caixa']) {
        await tester.tap(find.byKey(Key('table-layout-check-$code')));
      }
      await tester.pump();
      expect(find.byKey(const Key('table-layout-empty')), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const Key('table-layout-save'))).onPressed, isNull);
      await tester.tap(find.byKey(const Key('table-layout-close')));
      await tester.pumpAndSettle();
      expect(database.tableLayout(ana, 'sales.list'), isNull);

      // Escolha guardada e depois "Voltar ao padrão": guarda o padrão (listas vazias).
      store.save('sales.list', const TableLayout(shown: ['total'], hidden: ['codigo', 'data_e_hora', 'cliente', 'caixa']));
      await tester.pumpAndSettle();
      expect(headers(tester), ['TOTAL']);
      await tester.tap(find.byKey(const Key('pdv-table-columns-sales.list')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('table-layout-standard')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('table-layout-save')));
      await tester.pumpAndSettle();
      expect(headers(tester), ['CÓDIGO', 'DATA E HORA', 'CLIENTE', 'TOTAL', 'CAIXA']);
      expect(layoutOf(database, ana, 'sales.list'), [const <String>[], const <String>[]]);
    });

    testWidgets('sem ninguém no PDV ou tabela sem nome: sem o botão, todas as colunas', (tester) async {
      person.value = null;
      await show(tester);
      expect(find.byKey(const Key('pdv-table-columns-sales.list')), findsNothing);
      person.value = ana;
      await show(tester, layoutKey: null);
      expect(find.textContaining('COLUNAS'), findsNothing);
      expect(headers(tester), hasLength(5));
    });
  });
}
