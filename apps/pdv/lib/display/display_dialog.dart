import 'package:barcode/barcode.dart';
import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;

import '../core/error_display.dart';
import '../pos/pos_auth.dart';
import '../pos/pos_controller.dart';
import '../pos/pos_dialogs.dart';
import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import 'display_server.dart';

/// Quem mexe na tela do cliente: a mesma permissão de liberar a entrada no caixa (gerente).
const displayPermission = 'users.release_login';

/// Tela do cliente: ligar, parear o tablet pelo QR Code, esquecer e desligar. Sem a permissão, pede
/// o código e o PIN de quem tem.
Future<void> showCustomerDisplaySettings(BuildContext context, PosController controller, DisplayServer server) async {
  if (!controller.can(displayPermission)) {
    var released = false;
    await showDialog<bool>(
      context: context,
      builder: (_) => ReleaseDialog(
        controller: controller,
        title: 'Tela do cliente',
        message: 'Configurar o tablet do cliente precisa de liberação.',
        needsSupervisor: true,
        confirmLabel: 'Liberar',
        onConfirm: (code, pin) async => released = await controller.authorize(displayPermission, code, pin) != null,
      ),
    );
    if (!released || !context.mounted) return;
  }
  await showDialog<void>(context: context, builder: (_) => CustomerDisplayDialog(server: server));
  // O QR Code só vale com a janela aberta.
  server.cancelOffer();
}

class CustomerDisplayDialog extends StatefulWidget {
  const CustomerDisplayDialog({super.key, required this.server});

  final DisplayServer server;

  @override
  State<CustomerDisplayDialog> createState() => _CustomerDisplayDialogState();
}

class _CustomerDisplayDialogState extends State<CustomerDisplayDialog> {
  ErrorDisplay? _error;
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on PosException catch (error) {
      _error = ErrorDisplay.fromCode(error.code);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final server = widget.server;
    return ListenableBuilder(
      listenable: server,
      builder: (context, _) {
        final offer = server.offer;
        final status = !server.enabled
            ? 'Desligada'
            : server.connected
            ? 'Tablet conectado'
            : server.paired
            ? 'Esperando o tablet conectar'
            : 'Nenhum tablet pareado';
        return PdvWindow(
          size: PdvWindowSize.compact,
          title: 'Tela do cliente',
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(status, key: const Key('display-status'), style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              const Text('O tablet mostra a venda em tempo real e precisa estar na mesma rede deste caixa.'),
              if (offer != null) ...[
                const SizedBox(height: 16),
                Center(
                  child: Container(
                    key: const Key('display-qr'),
                    color: Colors.white,
                    padding: const EdgeInsets.all(12),
                    child: CustomPaint(size: const Size.square(260), painter: _QrPainter(offer.encode())),
                  ),
                ),
                const SizedBox(height: 8),
                const Text('Leia este código com o tablet. Vale por 5 minutos e só uma vez.'),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  '${_error!.message} ${_error!.action} ${_error!.reference}',
                  key: const Key('display-error'),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
          actions: [
            if (server.paired)
              TextButton(
                key: const Key('display-forget'),
                onPressed: _busy ? null : () => _run(server.forget),
                child: const Text('Esquecer o tablet'),
              ),
            if (server.enabled)
              TextButton(
                key: const Key('display-disable'),
                onPressed: _busy ? null : () => _run(server.disable),
                child: const Text('Desligar'),
              ),
            if (!server.enabled && server.paired)
              TextButton(
                key: const Key('display-enable'),
                onPressed: _busy ? null : () => _run(server.enable),
                child: const Text('Ligar'),
              ),
            FilledButton(
              key: const Key('display-pair'),
              autofocus: true,
              onPressed: _busy ? null : () => _run(server.createOffer),
              child: Text(server.paired ? 'Trocar o tablet' : 'Parear tablet'),
            ),
          ],
        );
      },
    );
  }
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.text);

  final String text;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.black
      ..isAntiAlias = false;
    for (final element in Barcode.qrCode().make(text, width: size.width, height: size.height, drawText: false)) {
      if (element is BarcodeBar && element.black) {
        canvas.drawRect(Rect.fromLTWH(element.left, element.top, element.width, element.height), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.text != text;
}
