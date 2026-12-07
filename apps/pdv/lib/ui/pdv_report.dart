import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import 'caps.dart';
import 'pdv_theme.dart';

/// Cartão de um número, grande, com o rótulo em cima e, se houver, uma linha de explicação embaixo.
/// Usado no extrato do cliente e nas informações do produto (as telas seguem o mesmo padrão).
class PdvFigure extends StatelessWidget {
  const PdvFigure({
    super.key,
    required this.label,
    required this.value,
    this.detail,
    this.warning = false,
    this.muted = false,
    this.accent,
  });

  final String label;
  final String value;
  final String? detail;
  final bool warning;

  /// Valor que não é número (sem permissão, sem dado): menor e apagado.
  final bool muted;

  /// Borda mais grossa nesta cor (comparação entre cartões, como os preços do produto).
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      // Pequeno para caber vários na tela (metade do tamanho antigo).
      width: 115,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: PdvColors.surface,
        borderRadius: BorderRadius.circular(PdvShape.panel),
        border: accent != null
            ? Border.all(color: accent!, width: 2)
            : Border.all(color: warning ? PdvColors.attention : PdvColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 10, color: PdvColors.inkSoft)),
          const SizedBox(height: 3),
          Text(
            value,
            style: TextStyle(
              fontSize: muted ? 11 : 15,
              fontWeight: muted ? FontWeight.w500 : FontWeight.w700,
              fontFeatures: tabularFigures,
              color: warning ? PdvColors.attention : (muted ? PdvColors.inkSoft : PdvColors.ink),
            ),
          ),
          if (detail != null) ...[
            const SizedBox(height: 2),
            Text(detail!, style: const TextStyle(fontSize: 10, color: PdvColors.inkSoft)),
          ],
        ],
      ),
    );
  }
}

/// Tabela de um bloco (extrato, informações do produto), com título e o aviso quando não há linhas.
class PdvTable extends StatelessWidget {
  const PdvTable({
    super.key,
    required this.title,
    required this.empty,
    required this.columns,
    required this.rows,
    this.numeric = const {},
    this.rowKeys,
    this.selected,
    this.onSelect,
  });

  final String title;
  final String empty;
  final List<String> columns;
  final List<List<String>> rows;

  /// Colunas de número: alinhadas à direita.
  final Set<int> numeric;
  final List<Key>? rowKeys;

  /// Linha marcada (consulta com detalhe embaixo) e o clique na linha. Sem [onSelect], só leitura.
  final int? selected;
  final ValueChanged<int>? onSelect;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: PdvColors.surface,
        borderRadius: BorderRadius.circular(PdvShape.panel),
        border: Border.all(color: PdvColors.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Text(title, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
          ),
          if (rows.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: Text(empty, style: const TextStyle(color: PdvColors.inkSoft)),
            )
          else
            // A tabela ocupa o cartão todo; se não couber, rola para o lado.
            LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: constraints.maxWidth),
              child: DataTable(
                showCheckboxColumn: false,
                // Letra e espaços pequenos para caber todas as colunas em telas pequenas.
                columnSpacing: 12,
                horizontalMargin: 10,
                headingRowHeight: 32,
                dataRowMinHeight: 30,
                dataRowMaxHeight: 40,
                headingTextStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: PdvColors.inkSoft),
                dataTextStyle: const TextStyle(fontSize: 12, color: PdvColors.ink),
                columns: [
                  for (var i = 0; i < columns.length; i += 1) DataColumn(label: Text(columns[i]), numeric: numeric.contains(i)),
                ],
                rows: [
                  for (var r = 0; r < rows.length; r += 1)
                    DataRow(
                      selected: selected == r,
                      onSelectChanged: onSelect == null ? null : (_) => onSelect!(r),
                      cells: [
                        for (var c = 0; c < rows[r].length; c += 1)
                          DataCell(Text(rows[r][c], key: c == 0 && rowKeys != null ? rowKeys![r] : null)),
                      ],
                    ),
                ],
              ),
              ),
              ),
            ),
        ],
      ),
    );
  }
}
