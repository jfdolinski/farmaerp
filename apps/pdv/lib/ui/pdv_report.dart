import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import 'caps.dart';
import 'pdv_theme.dart';
import 'table_layout.dart';

/// Cartão de um número, com o rótulo em cima e uma linha de explicação embaixo. Todos do mesmo
/// tamanho ([PdvFigure.width] x [PdvFigure.height]), em grade: rótulo, valor e explicação numa linha
/// cada (o que não cabe termina em "…" e aparece inteiro ao parar o mouse). Usado no extrato do
/// cliente e nas informações do produto (as telas seguem o mesmo padrão).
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

  static const double width = 150;
  static const double height = 68;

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
    const soft = TextStyle(fontSize: 10, color: PdvColors.inkSoft);
    return Tooltip(
      message: [label, value, ?detail].join('\n'),
      waitDuration: const Duration(milliseconds: 500),
      child: Container(
        width: width,
        height: height,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: PdvColors.surface,
          borderRadius: BorderRadius.circular(PdvShape.panel),
          border: accent != null
              ? Border.all(color: accent!, width: 2)
              : Border.all(color: warning ? PdvColors.attention : PdvColors.line),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: soft),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: muted ? 11 : 15,
                fontWeight: muted ? FontWeight.w500 : FontWeight.w700,
                fontFeatures: tabularFigures,
                color: warning ? PdvColors.attention : (muted ? PdvColors.inkSoft : PdvColors.ink),
              ),
            ),
            // A linha da explicação fica sempre reservada: todos os cartões com a mesma altura.
            Text(detail ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, style: soft),
          ],
        ),
      ),
    );
  }
}

/// Grade dos cartões: mesmo espaço entre eles em todas as telas.
class PdvFigureGrid extends StatelessWidget {
  const PdvFigureGrid({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Wrap(spacing: 8, runSpacing: 8, children: children);
}

/// Largura máxima de uma célula de texto: o que passar termina em "…" (inteiro ao parar o mouse).
const double pdvCellMaxWidth = 220;

/// Tabela de um bloco (extrato, informações do produto, consultas), com título e o aviso quando
/// não há linhas. As barras de rolagem ficam sempre à vista. Com [fill], a tabela ocupa a altura
/// que recebe e rola por dentro, com as barras presas nas bordas do quadro (consultas com lista
/// longa); sem [fill], cresce com as linhas e só rola para o lado.
class PdvTable extends StatefulWidget {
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
    this.fill = false,
    this.layoutKey,
    this.cellLeading,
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

  /// Ocupa a altura do pai e rola por dentro (o pai precisa dar uma altura limitada).
  final bool fill;

  /// Nome da tabela para a escolha de colunas de cada usuário ("sales.list"). Com ele, o título
  /// ganha o botão "Colunas" e a tabela mostra só as colunas escolhidas, na ordem escolhida.
  final String? layoutKey;

  /// Ícone antes do texto de uma célula (linha, coluna), como a marca de controlado no produto.
  final Widget? Function(int row, int column)? cellLeading;

  @override
  State<PdvTable> createState() => _PdvTableState();
}

class _PdvTableState extends State<PdvTable> {
  final _horizontal = ScrollController();
  final _vertical = ScrollController();

  @override
  void dispose() {
    _horizontal.dispose();
    _vertical.dispose();
    super.dispose();
  }

  /// Colunas mostradas, na ordem: as da escolha do usuário, ou todas.
  List<int> _visible(TableLayoutStore? store) {
    final key = widget.layoutKey;
    if (key == null || store == null || !store.available) {
      return [for (var i = 0; i < widget.columns.length; i += 1) i];
    }
    return store.read(key).visible(widget.columns);
  }

  Future<void> _editColumns(TableLayoutStore store) async {
    final key = widget.layoutKey!;
    final chosen = await showTableLayoutDialog(context, title: widget.title, columns: widget.columns, current: store.read(key));
    if (chosen != null) store.save(key, chosen);
  }

  Widget _cell(String text, int row, int column, bool first) {
    final key = first && widget.rowKeys != null ? widget.rowKeys![row] : null;
    final label = Text(text, key: key, maxLines: 1, overflow: TextOverflow.ellipsis);
    if (widget.numeric.contains(column)) return label;
    final leading = widget.cellLeading?.call(row, column);
    final box = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: pdvCellMaxWidth),
      child: leading == null ? label : Row(mainAxisSize: MainAxisSize.min, spacing: 4, children: [leading, Flexible(child: label)]),
    );
    return text.length > 24 ? Tooltip(message: text, waitDuration: const Duration(milliseconds: 500), child: box) : box;
  }

  Widget _table(List<int> visible) => DataTable(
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
          for (final i in visible) DataColumn(label: Text(widget.columns[i]), numeric: widget.numeric.contains(i)),
        ],
        rows: [
          for (var r = 0; r < widget.rows.length; r += 1)
            DataRow(
              selected: widget.selected == r,
              onSelectChanged: widget.onSelect == null ? null : (_) => widget.onSelect!(r),
              cells: [
                for (final c in visible)
                  DataCell(_cell(c < widget.rows[r].length ? widget.rows[r][c] : '', r, c, c == visible.first)),
              ],
            ),
        ],
      );

  /// A tabela ocupa o quadro todo; se não couber, rola para o lado (e, com [PdvTable.fill], para baixo).
  Widget _scrolling(List<int> visible) => LayoutBuilder(
        builder: (context, constraints) {
          final wide = ConstrainedBox(constraints: BoxConstraints(minWidth: constraints.maxWidth), child: _table(visible));
          if (!widget.fill) {
            return Scrollbar(
              key: const Key('pdv-table-hscroll'),
              controller: _horizontal,
              thumbVisibility: true,
              child: SingleChildScrollView(
                controller: _horizontal,
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.only(bottom: 10),
                child: wide,
              ),
            );
          }
          // As duas barras presas nas bordas do quadro: a de baixo não some no fim da lista.
          return Scrollbar(
            key: const Key('pdv-table-hscroll'),
            controller: _horizontal,
            thumbVisibility: true,
            child: Scrollbar(
              key: const Key('pdv-table-vscroll'),
              controller: _vertical,
              thumbVisibility: true,
              notificationPredicate: (notification) => notification.depth == 1,
              child: SingleChildScrollView(
                controller: _horizontal,
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: constraints.maxWidth),
                  child: SingleChildScrollView(
                    controller: _vertical,
                    padding: const EdgeInsets.only(bottom: 10, right: 10),
                    child: _table(visible),
                  ),
                ),
              ),
            ),
          );
        },
      );

  @override
  Widget build(BuildContext context) {
    final store = widget.layoutKey == null ? null : PdvTableLayouts.of(context);
    final editable = store != null && store.available;
    final body = widget.rows.isEmpty
        ? Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Text(widget.empty, style: const TextStyle(color: PdvColors.inkSoft)),
          )
        : _scrolling(_visible(store));
    return Container(
      decoration: BoxDecoration(
        color: PdvColors.surface,
        borderRadius: BorderRadius.circular(PdvShape.panel),
        border: Border.all(color: PdvColors.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: widget.fill ? MainAxisSize.max : MainAxisSize.min,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(16, editable ? 6 : 14, editable ? 6 : 16, editable ? 0 : 6),
            child: Row(
              children: [
                Expanded(child: Text(widget.title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700))),
                if (editable)
                  TextButton.icon(
                    key: Key('pdv-table-columns-${widget.layoutKey}'),
                    onPressed: () => _editColumns(store),
                    icon: const Icon(Icons.view_column_outlined, size: 18),
                    label: const Text('Colunas', style: TextStyle(fontSize: 12)),
                  ),
              ],
            ),
          ),
          if (widget.fill && widget.rows.isNotEmpty) Expanded(child: body) else body,
        ],
      ),
    );
  }
}
