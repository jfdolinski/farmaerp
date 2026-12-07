import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../core/text_fold.dart';
import 'caps.dart';
import 'pdv_theme.dart';
import 'pdv_window.dart';

/// Código estável de uma coluna, tirado do nome: "Data e hora" → "data_e_hora". É o que fica
/// guardado na escolha do usuário (o nome na tela pode ganhar acento ou maiúscula sem perder a
/// escolha).
String columnCode(String label) {
  final code = foldText(label).replaceAll(' ', '_');
  return code.length > 40 ? code.substring(0, 40) : code;
}

/// Escolha de colunas de uma tabela: as mostradas, na ordem, e as escondidas. Coluna que não está
/// em nenhuma das duas (nova numa versão do PDV) aparece no fim. As duas vazias: o padrão.
class TableLayout {
  const TableLayout({this.shown = const [], this.hidden = const []});

  static const standard = TableLayout();

  final List<String> shown;
  final List<String> hidden;

  bool get isStandard => shown.isEmpty && hidden.isEmpty;

  /// Posições das colunas a mostrar, na ordem escolhida. Nunca vazia quando há colunas: se a escolha
  /// esconder todas (colunas renomeadas), volta ao padrão.
  List<int> visible(List<String> columns) {
    final all = [for (var i = 0; i < columns.length; i += 1) i];
    if (isStandard) return all;
    final codes = [for (final label in columns) columnCode(label)];
    final result = <int>[
      for (final code in shown)
        if (codes.contains(code)) codes.indexOf(code),
    ];
    for (final i in all) {
      if (!result.contains(i) && !shown.contains(codes[i]) && !hidden.contains(codes[i])) result.add(i);
    }
    return result.isEmpty ? all : result;
  }
}

/// Onde a escolha de colunas de quem está no PDV fica guardada. Sem pessoa (ninguém entrou), não
/// há escolha e a tabela não mostra o botão.
abstract class TableLayoutStore extends ChangeNotifier {
  /// Há alguém no PDV para guardar a escolha.
  bool get available;

  TableLayout read(String tableKey);

  void save(String tableKey, TableLayout layout);
}

/// Deixa a escolha de colunas ao alcance das tabelas de todas as telas (inclusive as janelas).
class PdvTableLayouts extends InheritedNotifier<TableLayoutStore> {
  const PdvTableLayouts({super.key, required TableLayoutStore store, required super.child}) : super(notifier: store);

  static TableLayoutStore? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PdvTableLayouts>()?.notifier;
}

/// Janela para escolher as colunas: marcar as que aparecem, mudar a ordem e voltar ao padrão.
/// Devolve a escolha nova, ou nada se fechar sem salvar.
Future<TableLayout?> showTableLayoutDialog(
  BuildContext context, {
  required String title,
  required List<String> columns,
  required TableLayout current,
}) =>
    showDialog<TableLayout>(
      context: context,
      builder: (context) => _TableLayoutDialog(title: title, columns: columns, current: current),
    );

class _TableLayoutDialog extends StatefulWidget {
  const _TableLayoutDialog({required this.title, required this.columns, required this.current});

  final String title;
  final List<String> columns;
  final TableLayout current;

  @override
  State<_TableLayoutDialog> createState() => _TableLayoutDialogState();
}

class _TableLayoutDialogState extends State<_TableLayoutDialog> {
  /// Posições das colunas na ordem da lista e as marcadas.
  late List<int> _order;
  late Set<int> _checked;

  @override
  void initState() {
    super.initState();
    _reset(widget.current);
  }

  void _reset(TableLayout layout) {
    final visible = layout.visible(widget.columns);
    _order = [
      ...visible,
      for (var i = 0; i < widget.columns.length; i += 1)
        if (!visible.contains(i)) i,
    ];
    _checked = visible.toSet();
  }

  void _move(int position, int delta) => setState(() {
        final column = _order.removeAt(position);
        _order.insert(position + delta, column);
      });

  TableLayout _result() {
    final codes = [for (final label in widget.columns) columnCode(label)];
    final shown = [for (final i in _order) if (_checked.contains(i)) codes[i]];
    final hidden = [for (final i in _order) if (!_checked.contains(i)) codes[i]];
    // Igual ao padrão (todas, na ordem do sistema): guarda como padrão.
    final standard = hidden.isEmpty && [for (var i = 0; i < codes.length; i += 1) i].every((i) => _order[i] == i);
    return standard ? TableLayout.standard : TableLayout(shown: shown, hidden: hidden);
  }

  @override
  Widget build(BuildContext context) {
    return PdvWindow(
      key: const Key('table-layout-dialog'),
      title: 'Colunas: ${widget.title}',
      subtitle: 'Marque as colunas que quer ver e mude a ordem. Vale para você em qualquer caixa.',
      size: PdvWindowSize.compact,
      closeKey: const Key('table-layout-close'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var position = 0; position < _order.length; position += 1)
            Row(
              key: Key('table-layout-row-${columnCode(widget.columns[_order[position]])}'),
              children: [
                Checkbox(
                  key: Key('table-layout-check-${columnCode(widget.columns[_order[position]])}'),
                  value: _checked.contains(_order[position]),
                  onChanged: (value) => setState(() {
                    if (value == true) {
                      _checked.add(_order[position]);
                    } else {
                      _checked.remove(_order[position]);
                    }
                  }),
                ),
                Expanded(child: Text(widget.columns[_order[position]], style: const TextStyle(fontSize: 13))),
                IconButton(
                  key: Key('table-layout-up-${columnCode(widget.columns[_order[position]])}'),
                  tooltip: 'Subir',
                  onPressed: position == 0 ? null : () => _move(position, -1),
                  icon: const Icon(Icons.arrow_upward, size: 18),
                ),
                IconButton(
                  key: Key('table-layout-down-${columnCode(widget.columns[_order[position]])}'),
                  tooltip: 'Descer',
                  onPressed: position == _order.length - 1 ? null : () => _move(position, 1),
                  icon: const Icon(Icons.arrow_downward, size: 18),
                ),
              ],
            ),
        ],
      ),
      status: _checked.isEmpty
          ? const Text('Marque ao menos uma coluna.', key: Key('table-layout-empty'), style: TextStyle(color: PdvColors.attention))
          : null,
      actions: [
        OutlinedButton(
          key: const Key('table-layout-standard'),
          onPressed: () => setState(() => _reset(TableLayout.standard)),
          child: const Text('Voltar ao padrão'),
        ),
        FilledButton(
          key: const Key('table-layout-save'),
          onPressed: _checked.isEmpty ? null : () => Navigator.of(context).pop(_result()),
          child: const Text('Salvar'),
        ),
      ],
    );
  }
}
