import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:flutter/rendering.dart';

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
          boxShadow: PdvShape.shadow,
        ),
        // Nome e conteúdo centralizados no cartão.
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: soft),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: muted ? 11 : 15,
                fontWeight: muted ? FontWeight.w500 : FontWeight.w700,
                fontFeatures: tabularFigures,
                color: warning ? PdvColors.attention : (muted ? PdvColors.inkSoft : PdvColors.ink),
              ),
            ),
            // A linha da explicação fica sempre reservada: todos os cartões com a mesma altura.
            Text(detail ?? '', maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: soft),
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

/// Tamanho da letra das linhas da [PdvTable] e do nome das colunas.
const double pdvTableFontSize = 12;
const double pdvTableHeadingFontSize = 11;

/// Filtros de uma consulta na mesma letra da [PdvTable] de baixo: campos, rótulos, opções e botões
/// com a letra das linhas da tabela, e os campos mais baixos.
class PdvTableFilters extends StatelessWidget {
  const PdvTableFilters({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    TextStyle? sized(TextStyle? style) => (style ?? const TextStyle()).copyWith(fontSize: pdvTableFontSize);
    final text = theme.textTheme;
    return Theme(
      key: const Key('pdv-table-filters'),
      data: theme.copyWith(
        textTheme: text.copyWith(
          bodyLarge: sized(text.bodyLarge),
          bodyMedium: sized(text.bodyMedium),
          titleMedium: sized(text.titleMedium),
          labelLarge: sized(text.labelLarge),
          labelMedium: sized(text.labelMedium),
        ),
        inputDecorationTheme: theme.inputDecorationTheme.copyWith(
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          labelStyle: const TextStyle(fontSize: pdvTableFontSize, color: PdvColors.inkSoft),
          floatingLabelStyle: const TextStyle(fontSize: pdvTableFontSize),
          hintStyle: const TextStyle(fontSize: pdvTableFontSize, color: PdvColors.inkSoft),
        ),
        chipTheme: theme.chipTheme.copyWith(labelStyle: sized(theme.chipTheme.labelStyle ?? text.labelLarge)),
      ),
      child: DefaultTextStyle.merge(style: const TextStyle(fontSize: pdvTableFontSize), child: child),
    );
  }
}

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
    this.sortable = false,
    this.sortKeys,
    this.checked,
    this.onCheck,
    this.onCheckAll,
    this.checkEnabled,
    this.checkKeys,
    this.mirrored = false,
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

  /// Clicar no cabeçalho ordena por aquela coluna (de novo: inverte). Sem clique, a ordem de [rows].
  final bool sortable;

  /// Valor de cada célula para ordenar (número, data AAAA-MM-DD), na mesma forma de [rows]. Sem
  /// ele, ordena pelo texto (colunas de número pelo número do texto).
  final List<List<Comparable<dynamic>?>>? sortKeys;

  /// Linhas marcadas (pelo índice em [rows]). Com ele, a tabela ganha a coluna de marcar e o clique
  /// na linha marca ou desmarca ([onCheck]).
  final Set<int>? checked;
  final ValueChanged<int>? onCheck;

  /// Marcar ou desmarcar todas (a caixa do cabeçalho).
  final ValueChanged<bool>? onCheckAll;

  /// Linha que pode ser marcada. Sem ele, todas.
  final bool Function(int row)? checkEnabled;
  final List<Key>? checkKeys;

  /// Colunas da direita para a esquerda: a primeira (e a de marcar) fica na ponta direita.
  final bool mirrored;

  @override
  State<PdvTable> createState() => _PdvTableState();
}

/// Coluna da caixa de marcar (fora das colunas de dados e da escolha do usuário).
const _checkColumn = -1;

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

  Widget _table(List<int> visible) {
    final checking = widget.checked != null;
    var order = <int>[if (checking) _checkColumn, ...visible];
    if (widget.mirrored) order = order.reversed.toList();
    final rows = _rowOrder();
    final sortAt = _sortColumn == null ? -1 : order.indexOf(_sortColumn!);
    // O nome das colunas fica à vista quando a lista rola para baixo (dentro do quadro ou na tela).
    return PdvStickyHeading(
      child: DataTable(
      showCheckboxColumn: false,
      // Letra e espaços pequenos para caber todas as colunas em telas pequenas.
      columnSpacing: 12,
      horizontalMargin: 10,
      headingRowHeight: 32,
      dataRowMinHeight: 30,
      dataRowMaxHeight: 40,
      headingTextStyle: const TextStyle(fontSize: pdvTableHeadingFontSize, fontWeight: FontWeight.w600, color: PdvColors.inkSoft),
      dataTextStyle: const TextStyle(fontSize: pdvTableFontSize, color: PdvColors.ink),
      sortColumnIndex: sortAt < 0 ? null : sortAt,
      sortAscending: _ascending,
      columns: [
        for (final i in order)
          if (i == _checkColumn)
            DataColumn(label: _checkAll())
          else
            DataColumn(
              label: Text(widget.columns[i]),
              numeric: widget.numeric.contains(i),
              onSort: widget.sortable ? (_, _) => _sortBy(i) : null,
            ),
      ],
      rows: [
        for (final r in rows)
          DataRow(
            selected: widget.selected == r || (widget.checked?.contains(r) ?? false),
            onSelectChanged: checking
                ? (_canCheck(r) && widget.onCheck != null ? (_) => widget.onCheck!(r) : null)
                : (widget.onSelect == null ? null : (_) => widget.onSelect!(r)),
            cells: [
              for (final c in order)
                if (c == _checkColumn)
                  DataCell(
                    Checkbox(
                      key: widget.checkKeys?[r],
                      value: widget.checked!.contains(r),
                      onChanged: _canCheck(r) && widget.onCheck != null ? (_) => widget.onCheck!(r) : null,
                    ),
                  )
                else
                  DataCell(_cell(c < widget.rows[r].length ? widget.rows[r][c] : '', r, c, c == visible.first)),
            ],
          ),
      ],
      ),
    );
  }

  bool _canCheck(int row) => widget.checkEnabled?.call(row) ?? true;

  /// Caixa do cabeçalho: marcada quando todas as que podem estão marcadas.
  Widget _checkAll() {
    final enabled = [for (var r = 0; r < widget.rows.length; r += 1) if (_canCheck(r)) r];
    final all = enabled.isNotEmpty && enabled.every(widget.checked!.contains);
    return Checkbox(
      key: const Key('pdv-table-check-all'),
      value: all,
      onChanged: widget.onCheckAll == null || enabled.isEmpty ? null : (_) => widget.onCheckAll!(!all),
    );
  }

  /// Coluna e sentido da ordenação escolhidos no cabeçalho (nulo: a ordem de [PdvTable.rows]).
  int? _sortColumn;
  bool _ascending = true;

  void _sortBy(int column) => setState(() {
    if (_sortColumn == column) {
      _ascending = !_ascending;
    } else {
      _sortColumn = column;
      _ascending = true;
    }
  });

  /// Valor da célula para ordenar: o informado, o número do texto (colunas de número) ou o texto.
  Comparable<dynamic>? _sortValue(int row, int column) {
    final given = widget.sortKeys;
    if (given != null && row < given.length && column < given[row].length) return given[row][column];
    final text = column < widget.rows[row].length ? widget.rows[row][column] : '';
    if (widget.numeric.contains(column)) {
      final digits = text.replaceAll(RegExp(r'[^\d,\-]'), '').replaceAll(',', '.');
      return num.tryParse(digits);
    }
    return text.toLowerCase();
  }

  /// Ordem das linhas na tela (índices de [PdvTable.rows]). Vazio por último; empate, a ordem original.
  List<int> _rowOrder() {
    final all = [for (var r = 0; r < widget.rows.length; r += 1) r];
    final column = _sortColumn;
    if (column == null || column >= widget.columns.length) return all;
    all.sort((a, b) {
      final x = _sortValue(a, column);
      final y = _sortValue(b, column);
      int result;
      if (x == null && y == null) {
        result = 0;
      } else if (x == null) {
        return 1;
      } else if (y == null) {
        return -1;
      } else {
        result = _ascending ? x.compareTo(y) : y.compareTo(x);
      }
      return result != 0 ? result : a.compareTo(b);
    });
    return all;
  }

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

  /// A tabela espelhada já abriu rolada para a direita (onde ficam a primeira coluna e a de marcar).
  bool _atRightEnd = false;

  @override
  Widget build(BuildContext context) {
    if (widget.mirrored && !_atRightEnd) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_horizontal.hasClients) return;
        _atRightEnd = true;
        _horizontal.jumpTo(_horizontal.position.maxScrollExtent);
      });
    }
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
        boxShadow: PdvShape.shadow,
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

/// Cabeçalho fixo da tabela: quando a lista rola para baixo (dentro do quadro da [PdvTable] ou a tela
/// em volta dela), a linha com o nome das colunas fica presa no alto da área visível, por cima das
/// linhas, até a tabela acabar. É a própria linha da tabela desenhada de novo no alto, por isso as
/// colunas ficam sempre alinhadas e o clique nela (ordenar, marcar todas) funciona como antes.
class PdvStickyHeading extends StatelessWidget {
  const PdvStickyHeading({super.key, required this.child});

  /// A tabela (um [DataTable]); a primeira linha dela é o cabeçalho.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scrollable = Scrollable.maybeOf(context, axis: Axis.vertical);
    return _StickyHeadingBox(scrollable: scrollable, position: scrollable?.position, child: child);
  }
}

class _StickyHeadingBox extends SingleChildRenderObjectWidget {
  const _StickyHeadingBox({required this.scrollable, required this.position, required super.child});

  final ScrollableState? scrollable;
  final ScrollPosition? position;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderPdvStickyHeading(scrollable, position);

  @override
  void updateRenderObject(BuildContext context, RenderPdvStickyHeading renderObject) =>
      renderObject.update(scrollable, position);
}

/// A caixa que desenha o cabeçalho preso (ver [PdvStickyHeading]).
class RenderPdvStickyHeading extends RenderProxyBox {
  RenderPdvStickyHeading(this._scrollable, this._position);

  ScrollableState? _scrollable;
  ScrollPosition? _position;

  /// Quanto o cabeçalho desceu no último desenho (zero: no lugar dele) e onde ele ficou.
  double _shift = 0;
  Rect? _heading;

  /// Quanto o cabeçalho desceu para ficar à vista e onde ele foi desenhado (nulo: no lugar dele).
  double get headingShift => _shift;
  Rect? get headingRect => _heading;

  void update(ScrollableState? scrollable, ScrollPosition? position) {
    if (identical(scrollable, _scrollable) && identical(position, _position)) return;
    _position?.removeListener(markNeedsPaint);
    _scrollable = scrollable;
    _position = position;
    if (attached) _position?.addListener(markNeedsPaint);
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _position?.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    _position?.removeListener(markNeedsPaint);
    super.detach();
  }

  RenderTable? _table() {
    RenderTable? found;
    void visit(RenderObject object) {
      if (found != null) return;
      if (object is RenderTable) {
        found = object;
        return;
      }
      object.visitChildren(visit);
    }

    if (child != null) visit(child!);
    return found;
  }

  /// Quanto do alto desta caixa já passou do alto da área que rola (zero: ainda está à vista).
  double _hidden() {
    final box = _scrollable?.context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return 0;
    final top = localToGlobal(Offset.zero, ancestor: box).dy;
    return top < 0 ? -top : 0;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    _shift = 0;
    _heading = null;
    final table = _table();
    if (table == null || !table.hasSize || table.rows < 2) return;
    final origin = table.localToGlobal(Offset.zero, ancestor: this);
    final heading = table.getRowBox(0).shift(origin);
    final last = table.getRowBox(table.rows - 1).shift(origin);
    final shift = (_hidden() - heading.top).clamp(0.0, last.bottom - heading.bottom);
    if (shift <= 0) return;
    _shift = shift;
    _heading = heading.shift(Offset(0, shift));
    final canvas = context.canvas;
    canvas.drawRect(_heading!.shift(offset), Paint()..color = PdvColors.surface);
    for (final cell in table.row(0)) {
      final data = cell.parentData! as TableCellParentData;
      context.paintChild(cell, offset + origin + data.offset + Offset(0, shift));
    }
    // A linha de baixo do cabeçalho, como na tabela.
    final bottom = _heading!.shift(offset);
    context.canvas.drawRect(Rect.fromLTRB(bottom.left, bottom.bottom - 1, bottom.right, bottom.bottom), Paint()..color = PdvColors.line);
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final heading = _heading;
    if (_shift > 0 && heading != null && heading.contains(position)) {
      // O clique no cabeçalho preso vai para o cabeçalho da tabela (ordenar, marcar todas).
      return result.addWithPaintOffset(
        offset: Offset(0, _shift),
        position: position,
        hitTest: (result, transformed) => super.hitTest(result, position: transformed),
      );
    }
    return super.hitTest(result, position: position);
  }
}
