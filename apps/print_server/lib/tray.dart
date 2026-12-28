import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

/// Ícone perto do relógio: fechar a janela só a esconde (as impressoras continuam compartilhadas).
/// Clicar no ícone abre a janela; o menu do ícone tem Abrir e Sair.
class TrayKeeper with TrayListener, WindowListener {
  TrayKeeper({required this.onExit, this.onOpen});

  /// Antes de sair de verdade: para o servidor.
  final Future<void> Function() onExit;

  /// A janela foi aberta pelo ícone.
  final Future<void> Function()? onOpen;

  Future<void> start({required bool hidden}) async {
    await windowManager.ensureInitialized();
    await windowManager.setPreventClose(true);
    windowManager.addListener(this);
    trayManager.addListener(this);
    await trayManager.setIcon('assets/app_icon.ico');
    await trayManager.setToolTip('Suri Impressão: impressoras compartilhadas com os PDVs');
    await trayManager.setContextMenu(Menu(items: [
      MenuItem(key: 'open', label: 'Abrir o Suri Impressão'),
      MenuItem.separator(),
      MenuItem(key: 'exit', label: 'Sair (os PDVs deixam de imprimir aqui)'),
    ]));
    // Na entrada do Windows o app começa só no ícone.
    if (hidden) await windowManager.hide();
  }

  Future<void> _open() async {
    await windowManager.show();
    await windowManager.focus();
    await onOpen?.call();
  }

  @override
  void onWindowClose() => windowManager.hide();

  @override
  void onTrayIconMouseDown() => _open();

  @override
  void onTrayIconRightMouseDown() => trayManager.popUpContextMenu();

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    if (menuItem.key == 'open') return _open();
    if (menuItem.key == 'exit') {
      await onExit();
      await trayManager.destroy();
      await windowManager.setPreventClose(false);
      await windowManager.destroy();
    }
  }
}
