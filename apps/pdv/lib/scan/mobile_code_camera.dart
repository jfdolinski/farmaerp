import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import 'code_camera.dart';

/// Câmera do celular ou tablet (Android), pela mobile_scanner: a leitura é feita no aparelho, sem internet.
class MobileCodeCamera implements CodeCamera {
  const MobileCodeCamera();

  static const front = 'front';
  static const back = 'back';
  static const _channel = MethodChannel('br.com.farmaerp.farmaerp_pdv/scan');

  @override
  Future<List<CameraOption>> cameras() async => const [(id: back, label: 'Traseira'), (id: front, label: 'Frontal')];

  @override
  Widget view({required String id, required ValueChanged<String> onCode, required VoidCallback onFailure}) =>
      _MobileView(facing: id == front ? CameraFacing.front : CameraFacing.back, onCode: onCode, onFailure: onFailure);

  @override
  void signalRead() {
    // O som de alerta do Flutter não existe no Android: o bipe é do próprio app (MainActivity).
    unawaited(_channel.invokeMethod<void>('beep').catchError((Object _) {}));
    unawaited(HapticFeedback.mediumImpact());
  }

  /// A própria imagem solta a câmera ao sair da tela.
  @override
  void closed() {}
}

class _MobileView extends StatefulWidget {
  const _MobileView({required this.facing, required this.onCode, required this.onFailure});

  final CameraFacing facing;
  final ValueChanged<String> onCode;
  final VoidCallback onFailure;

  @override
  State<_MobileView> createState() => _MobileViewState();
}

class _MobileViewState extends State<_MobileView> {
  late final _camera = MobileScannerController(
    facing: widget.facing,
    // Código pequeno de caixa de remédio não aparece bem na resolução padrão (640 x 480).
    cameraResolution: const Size(1280, 720),
    formats: const [
      BarcodeFormat.ean13,
      BarcodeFormat.ean8,
      BarcodeFormat.upcA,
      BarcodeFormat.code128,
      BarcodeFormat.qrCode,
    ],
  );

  /// Troca de câmera uma de cada vez: a anterior precisa fechar antes de a outra abrir.
  Future<void> _switching = Future.value();

  @override
  void initState() {
    super.initState();
    _camera.addListener(_onState);
  }

  void _onState() {
    if (_camera.value.error != null && mounted) widget.onFailure();
  }

  @override
  void didUpdateWidget(_MobileView old) {
    super.didUpdateWidget(old);
    if (old.facing == widget.facing) return;
    final facing = widget.facing;
    _switching = _switching.then((_) async {
      if (!mounted) return;
      try {
        await _camera.stop();
        await _camera.start(cameraDirection: facing);
      } on Object {
        if (mounted) widget.onFailure();
      }
    });
  }

  @override
  void dispose() {
    _camera.removeListener(_onState);
    unawaited(_camera.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      MobileScanner(
        controller: _camera,
        onDetect: (capture) {
          for (final barcode in capture.barcodes) {
            final value = barcode.rawValue?.trim() ?? '';
            if (value.isNotEmpty) return widget.onCode(value);
          }
        },
        // A janela mostra a mensagem do erro no lugar da imagem.
        errorBuilder: (context, error) => const SizedBox.shrink(),
      ),
      ValueListenableBuilder(
        valueListenable: _camera,
        builder: (context, state, _) => state.torchState == TorchState.unavailable
            ? const SizedBox.shrink()
            : Align(
                alignment: Alignment.bottomRight,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: IconButton.filledTonal(
                    tooltip: 'Lanterna',
                    onPressed: _camera.toggleTorch,
                    icon: Icon(state.torchState == TorchState.on ? Icons.flashlight_off : Icons.flashlight_on),
                  ),
                ),
              ),
      ),
    ],
  );
}
