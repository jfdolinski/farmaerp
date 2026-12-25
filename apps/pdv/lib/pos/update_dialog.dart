import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import '../update/update_service.dart' show UpdateCheck;
import 'pos_controller.dart';

/// Janela do botão "Atualizar o PDV": com a versão já baixada, confirma e instala; sem ela, busca na
/// hora a versão liberada para o terminal.
Future<void> showUpdateDialog(BuildContext context, PosController controller) {
  controller.clearNotice();
  return showDialog<void>(context: context, routeSettings: const RouteSettings(name: 'atualizacao'), builder: (_) => _UpdateDialog(controller: controller));
}

class _UpdateDialog extends StatefulWidget {
  const _UpdateDialog({required this.controller});

  final PosController controller;

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  UpdateCheck? _result;
  bool _installing = false;

  @override
  void initState() {
    super.initState();
    // Sem versão baixada: já começa a procurar.
    if (widget.controller.updater?.readyVersion.value == null && widget.controller.updateBlockedCode == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _check());
    }
  }

  Future<void> _check() async {
    final result = await widget.controller.checkPdvUpdate();
    if (mounted) setState(() => _result = result);
  }

  Future<void> _install() async {
    setState(() => _installing = true);
    await widget.controller.applyPdvUpdate();
    // Se chegou aqui, não instalou (bloqueio): o aviso fica na janela.
    if (mounted) setState(() => _installing = false);
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final updater = controller.updater;
    return ListenableBuilder(
      listenable: Listenable.merge([controller, if (updater != null) updater.readyVersion]),
      builder: (context, _) {
        final ready = updater?.readyVersion.value;
        final notice = controller.notice;
        final blocked = controller.updateBlockedCode != null;
        final String text;
        if (_installing) {
          text = 'Instalando a versão $ready. O PDV fecha e abre sozinho de novo.';
        } else if (ready != null && (updater?.confirmedByDevice ?? false)) {
          text = 'A versão $ready está pronta. Toque em Instalar agora e confirme em Atualizar na janela do Android. '
              'Na primeira vez, o Android pede para permitir a instalação pelo Suri PDV. '
              'Depois de instalar, abra o Suri PDV de novo. O caixa continua aberto.';
        } else if (ready != null) {
          text = 'A versão $ready está pronta. O PDV vai fechar, instalar a versão nova e abrir sozinho de novo. '
              'Leva cerca de 1 minuto. O caixa continua aberto.';
        } else if (controller.updatingPdv) {
          text = 'Procurando a versão liberada para este terminal…';
        } else if (_result == UpdateCheck.upToDate) {
          text = 'O PDV já está na versão mais recente (${updater?.currentVersion}).';
        } else if (_result == UpdateCheck.unsupported) {
          text = 'Neste sistema a atualização ainda é feita pelo instalador.';
        } else {
          text = 'Versão instalada: ${updater?.currentVersion}.';
        }
        return PdvWindow(
          size: PdvWindowSize.compact,
          key: const Key('update-dialog'),
          title: 'Atualizar o PDV',
          content: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 10,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (notice != null)
                Container(
                  key: const Key('update-notice'),
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  color: Theme.of(context).colorScheme.errorContainer,
                  child: Text('${notice.message} ${notice.action}'),
                ),
              Text(text, key: const Key('update-text')),
              if (controller.updatingPdv || _installing) const LinearProgressIndicator(),
            ],
          ),
          actions: [
            TextButton(onPressed: _installing ? null : () => Navigator.of(context).pop(), child: const Text('Voltar')),
            if (ready != null)
              FilledButton(
                key: const Key('update-install'),
                onPressed: blocked || _installing ? null : _install,
                child: const Text('Instalar agora'),
              )
            else
              FilledButton(
                key: const Key('update-check'),
                onPressed: blocked || controller.updatingPdv ? null : _check,
                child: const Text('Procurar de novo'),
              ),
          ],
        );
      },
    );
  }
}

/// Faixa no topo de todas as telas quando há versão baixada esperando a instalação.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key, required this.readyVersion, required this.child});

  final ValueListenable<String?> readyVersion;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String?>(
    valueListenable: readyVersion,
    builder: (context, version, _) => Column(
      children: [
        if (version != null)
          Material(
            key: const Key('update-banner'),
            color: Theme.of(context).colorScheme.tertiaryContainer,
            child: SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Row(children: [
                  Icon(Icons.system_update_alt, size: 18, color: Theme.of(context).colorScheme.onTertiaryContainer),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Atualização disponível: versão $version. Ela é instalada ao fechar o caixa ou na próxima abertura do PDV.',
                      style: TextStyle(color: Theme.of(context).colorScheme.onTertiaryContainer),
                    ),
                  ),
                ]),
              ),
            ),
          ),
        Expanded(child: child),
      ],
    ),
  );
}
