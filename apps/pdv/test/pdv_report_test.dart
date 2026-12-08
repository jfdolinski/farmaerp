import 'package:farmaerp_pdv/ui/pdv_report.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Cartões e tabelas das consultas do PDV: mesmo tamanho para todos os cartões e barras de rolagem
/// sempre à vista, presas nas bordas do quadro.
void main() {
  Future<void> show(WidgetTester tester, Widget child, {Size surface = const Size(800, 600)}) async {
    await tester.binding.setSurfaceSize(surface);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
    await tester.pumpAndSettle();
  }

  testWidgets('cartões: todos do mesmo tamanho, com ou sem explicação e com rótulo comprido', (tester) async {
    await show(
      tester,
      const PdvFigureGrid(children: [
        PdvFigure(key: Key('a'), label: 'Preço', value: 'R\$ 10,00'),
        PdvFigure(key: Key('b'), label: 'Um rótulo comprido demais para caber numa linha só', value: 'R\$ 1.234.567,89', detail: '3 vendas'),
        PdvFigure(key: Key('c'), label: 'Custo médio', value: 'Sem permissão', muted: true),
      ]),
    );
    const size = Size(PdvFigure.width, PdvFigure.height);
    for (final key in ['a', 'b', 'c']) {
      expect(tester.getSize(find.byKey(Key(key))), size, reason: key);
    }
    // Lado a lado, alinhados pelo alto.
    expect(tester.getTopLeft(find.byKey(const Key('b'))).dy, tester.getTopLeft(find.byKey(const Key('a'))).dy);
    expect(tester.takeException(), isNull);
  });

  final columns = [for (var i = 0; i < 12; i += 1) 'Coluna $i'];
  List<List<String>> rows(int count) => [
        for (var r = 0; r < count; r += 1) [for (var c = 0; c < 12; c += 1) 'Linha $r coluna $c com texto'],
      ];

  testWidgets('tabela que ocupa a altura: as duas barras à vista e presas nas bordas do quadro', (tester) async {
    await show(
      tester,
      SizedBox(
        width: 600,
        height: 300,
        child: PdvTable(key: const Key('t'), fill: true, title: 'Vendas', empty: 'Nada', columns: columns, rows: rows(40)),
      ),
    );
    final table = tester.getRect(find.byKey(const Key('t')));
    final horizontal = tester.getRect(find.byKey(const Key('pdv-table-hscroll')));
    // A área que rola termina no fim do quadro (a barra de baixo não fica depois da última linha).
    expect(horizontal.bottom, closeTo(table.bottom, 2));
    expect(horizontal.right, closeTo(table.right, 2));
    final bars = tester.widgetList<Scrollbar>(find.byType(Scrollbar)).toList();
    expect(bars, hasLength(2));
    expect(bars.every((bar) => bar.thumbVisibility == true), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tabela que cresce com as linhas: barra de lado à vista; texto longo termina em "…"', (tester) async {
    final long = 'Cliente com um nome muito comprido que não cabe na coluna da consulta';
    await show(
      tester,
      SingleChildScrollView(
        child: PdvTable(title: 'Itens', empty: 'Nada', columns: const ['Cliente', 'Total'], numeric: const {1}, rows: [
          [long, 'R\$ 10,00'],
        ]),
      ),
    );
    final bar = tester.widget<Scrollbar>(find.byKey(const Key('pdv-table-hscroll')));
    expect(bar.thumbVisibility, isTrue);
    final cell = find.text(long.toUpperCase());
    expect(tester.getSize(cell).width, lessThanOrEqualTo(pdvCellMaxWidth));
    expect(find.byTooltip(long), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tabela espelhada: a caixa de marcar e a primeira coluna na direita; ordena e marca', (tester) async {
    final checked = <int>{};
    final all = <bool>[];
    await show(
      tester,
      StatefulBuilder(
        builder: (context, setState) => SingleChildScrollView(
          child: PdvTable(
            title: 'Contas',
            empty: 'Nada',
            columns: const ['Vencimento', 'Produto', 'Total'],
            numeric: const {2},
            sortable: true,
            mirrored: true,
            rows: const [
              ['10/12/2026', 'Dipirona', 'R\$ 1.250,00'],
              ['05/12/2026', 'Amoxicilina', 'R\$ 9,90'],
              ['20/12/2026', 'Cetirizina', 'R\$ 30,00'],
            ],
            sortKeys: const [
              ['2026-12-10', 'dipirona', 125000],
              ['2026-12-05', 'amoxicilina', 990],
              ['2026-12-20', 'cetirizina', 3000],
            ],
            checked: checked,
            checkEnabled: (row) => row != 2,
            checkKeys: const [Key('c0'), Key('c1'), Key('c2')],
            onCheck: (row) => setState(() => checked.contains(row) ? checked.remove(row) : checked.add(row)),
            onCheckAll: all.add,
          ),
        ),
      ),
      surface: const Size(1000, 600),
    );
    double x(String text) => tester.getCenter(find.text(text.toUpperCase())).dx;
    double y(String text) => tester.getCenter(find.text(text.toUpperCase())).dy;
    // Da direita para a esquerda: marcar, Vencimento, Produto, Total.
    expect(tester.getCenter(find.byKey(const Key('c0'))).dx, greaterThan(x('Vencimento')));
    expect(x('Vencimento'), greaterThan(x('Produto')));
    expect(x('Produto'), greaterThan(x('Total')));
    // Sem clique, a ordem recebida.
    expect(y('Dipirona'), lessThan(y('Amoxicilina')));
    // Pelo vencimento: o mais antigo primeiro; de novo, o contrário.
    await tester.tap(find.text('VENCIMENTO'));
    await tester.pumpAndSettle();
    expect(y('Amoxicilina'), lessThan(y('Dipirona')));
    expect(y('Dipirona'), lessThan(y('Cetirizina')));
    await tester.tap(find.text('VENCIMENTO'));
    await tester.pumpAndSettle();
    expect(y('Cetirizina'), lessThan(y('Amoxicilina')));
    // Total pelo valor (R$ 1.250,00 depois de R$ 30,00), não pelo texto.
    await tester.tap(find.text('TOTAL'));
    await tester.pumpAndSettle();
    expect(y('R\$ 9,90'), lessThan(y('R\$ 30,00')));
    expect(y('R\$ 30,00'), lessThan(y('R\$ 1.250,00')));
    // Marca pela caixa e pela linha; a linha bloqueada não marca.
    await tester.tap(find.byKey(const Key('c0')));
    await tester.pump();
    await tester.tap(find.text('AMOXICILINA'));
    await tester.pump();
    await tester.tap(find.byKey(const Key('c2')));
    await tester.pump();
    expect(checked, {0, 1});
    await tester.tap(find.byKey(const Key('pdv-table-check-all')));
    expect(all, [false]);
    expect(tester.takeException(), isNull);
  });
}
