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
      width: 230,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: PdvColors.surface,
        borderRadius: BorderRadius.circular(PdvShape.panel),
        border: accent != null
            ? Border.all(color: accent!, width: 3)
            : Border.all(color: warning ? PdvColors.attention : PdvColors.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 13, color: PdvColors.inkSoft)),
          const SizedBox(height: 6),
          Text(
            value,
            style: TextStyle(
              fontSize: muted ? 18 : 26,
              fontWeight: muted ? FontWeight.w500 : FontWeight.w700,
              fontFeatures: tabularFigures,
              color: warning ? PdvColors.attention : (muted ? PdvColors.inkSoft : PdvColors.ink),
            ),
          ),
          if (detail != null) ...[
            const SizedBox(height: 4),
            Text(detail!, style: const TextStyle(fontSize: 13, color: PdvColors.inkSoft)),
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
    this.compact = false,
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

  /// Letra e linhas menores, para caber em telas pequenas (informações do produto).
  final bool compact;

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
            child: Text(title, style: TextStyle(fontSize: compact ? 15 : 17, fontWeight: FontWeight.w700)),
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
                columnSpacing: compact ? 16 : 24,
                horizontalMargin: compact ? 12 : 16,
                headingRowHeight: compact ? 32 : 40,
                dataRowMinHeight: compact ? 30 : 40,
                dataRowMaxHeight: compact ? 40 : 52,
                headingTextStyle: TextStyle(fontSize: compact ? 11 : 13, fontWeight: FontWeight.w600, color: PdvColors.inkSoft),
                dataTextStyle: compact ? const TextStyle(fontSize: 12, color: PdvColors.ink) : null,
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
