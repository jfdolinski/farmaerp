import 'package:flutter/material.dart' hide Text;

import '../ui/caps.dart';
import '../ui/pdv_theme.dart';
import '../ui/pdv_window.dart';
import 'pos_controller.dart';

/// Opção do menu do PDV. onPressed nulo: aparece apagada (ex.: sem internet).
class MenuEntry {
  const MenuEntry({required this.key, required this.icon, required this.label, required this.onPressed, this.shortcut, this.count});

  final Key key;
  final IconData icon;
  final String label;
  final String? shortcut;
  final VoidCallback? onPressed;

  /// Quantidade pendente (ex.: pedidos esperando separação): aparece num selo sobre o ícone.
  final int? count;
}

/// Grupo de opções do menu (Atendimento, Caixa, Vendas, Sistema). Sem opções, não aparece.
class MenuGroup {
  const MenuGroup({required this.key, required this.icon, required this.label, required this.entries});

  final Key key;
  final IconData icon;
  final String label;
  final List<MenuEntry> entries;
}

/// Conteúdo do menu: os grupos e, no rodapé, as opções soltas (Retaguarda e Sair).
typedef PosMenu = ({List<MenuGroup> groups, List<MenuEntry> footer});

/// Botão flutuante do menu, embaixo à esquerda. Faz parte do campo de leitura: tocar nele não tira o
/// cursor de lá, então o leitor de código continua funcionando.
class PosMenuButton extends StatelessWidget {
  const PosMenuButton({super.key, required this.controller, required this.menu, this.count});

  /// Espaço que o botão ocupa no fim da área da venda: a lista de itens rola até acima dele.
  static const clearance = 64.0;

  final PosController controller;

  /// Monta o menu na hora de mostrar: acompanha a venda enquanto a tela está aberta.
  final PosMenu Function() menu;

  /// Pendências de alguma opção, no selo do botão.
  final int? count;

  @override
  Widget build(BuildContext context) {
    final bar = Theme.of(context).appBarTheme;
    final pending = count ?? 0;
    return TextFieldTapRegion(
      child: Badge(
        key: const Key('menu-count'),
        isLabelVisible: pending > 0,
        label: Text('$pending'),
        backgroundColor: Colors.red.shade700,
        textColor: Colors.white,
        child: FloatingActionButton.extended(
          key: const Key('menu-open'),
          heroTag: null,
          backgroundColor: bar.backgroundColor,
          foregroundColor: bar.foregroundColor,
          icon: const Icon(Icons.apps),
          label: const Text('Menu', style: TextStyle(fontWeight: FontWeight.w700)),
          onPressed: () => showDialog<void>(
            context: context,
            routeSettings: const RouteSettings(name: 'menu'),
            builder: (_) => _PosMenuWindow(controller: controller, menu: menu),
          ),
        ),
      ),
    );
  }
}

class _PosMenuWindow extends StatelessWidget {
  const _PosMenuWindow({required this.controller, required this.menu});

  final PosController controller;
  final PosMenu Function() menu;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final (:groups, :footer) = menu();
      final shown = [for (final group in groups) if (group.entries.isNotEmpty) group];
      return PdvWindow(
        key: const Key('pos-menu'),
        title: 'Menu',
        actions: [for (final entry in footer) _EntryButton(entry: entry, expand: false)],
        content: LayoutBuilder(
          builder: (context, box) {
            // Um grupo por coluna; em tela estreita, os grupos descem para a linha de baixo.
            const gap = 20.0;
            final columns = (box.maxWidth / 250).floor().clamp(1, shown.isEmpty ? 1 : shown.length);
            final width = (box.maxWidth - gap * (columns - 1)) / columns;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [for (final group in shown) SizedBox(width: width, child: _Group(group: group))],
            );
          },
        ),
      );
    },
  );
}

class _Group extends StatelessWidget {
  const _Group({required this.group});

  final MenuGroup group;

  @override
  Widget build(BuildContext context) => Column(
    key: group.key,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    spacing: 8,
    children: [
      Row(
        spacing: 8,
        children: [
          Icon(group.icon, size: 22, color: PdvColors.inkSoft),
          Flexible(
            child: Text(group.label, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: PdvColors.inkSoft)),
          ),
        ],
      ),
      for (final entry in group.entries) _EntryButton(entry: entry),
    ],
  );
}

class _EntryButton extends StatelessWidget {
  const _EntryButton({required this.entry, this.expand = true});

  final MenuEntry entry;

  /// Ocupa a largura da coluna, com a tecla no canto. Falso no rodapé: só o tamanho do nome.
  final bool expand;

  @override
  Widget build(BuildContext context) {
    final action = entry.onPressed;
    final label = Text(entry.label, style: const TextStyle(fontWeight: FontWeight.w600));
    final icon = Icon(entry.icon, size: 22);
    return OutlinedButton(
      key: entry.key,
      style: OutlinedButton.styleFrom(
        backgroundColor: PdvColors.surface,
        minimumSize: const Size(64, 52),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      ),
      // O menu fecha antes: a janela da opção abre sobre a venda, e o Esc dela volta para a venda.
      onPressed: action == null
          ? null
          : () {
              Navigator.of(context).pop();
              action();
            },
      child: Row(
        mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
        spacing: 12,
        children: [
          (entry.count ?? 0) > 0
              ? Badge(label: Text('${entry.count}'), backgroundColor: Colors.red.shade700, textColor: Colors.white, child: icon)
              : icon,
          expand ? Expanded(child: label) : label,
          if (entry.shortcut case final shortcut?)
            Text(shortcut, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: PdvColors.inkSoft)),
        ],
      ),
    );
  }
}
