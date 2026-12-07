import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import 'errors.dart';
import 'screens.dart';

/// Leitor de código de barras: ocupa o espaço que receber e chama [onCode] a cada leitura.
/// Os testes trocam a câmera por um dublê.
typedef ScannerBuilder = Widget Function(BuildContext context, void Function(String code) onCode);

/// A câmera do celular lendo códigos de barras em linha (Code 128, o do DANFE e o EAN dos produtos).
Widget cameraScanner(BuildContext context, void Function(String code) onCode) => _CameraScanner(onCode: onCode);

/// A câmera lendo o QR Code de vínculo de "Minha conta".
Widget cameraQrScanner(BuildContext context, void Function(String code) onCode) => _CameraScanner(onCode: onCode, qr: true);

class _CameraScanner extends StatefulWidget {
  const _CameraScanner({required this.onCode, this.qr = false});

  final void Function(String code) onCode;

  /// Lê QR Code em vez dos códigos de barras em linha.
  final bool qr;

  @override
  State<_CameraScanner> createState() => _CameraScannerState();
}

class _CameraScannerState extends State<_CameraScanner> {
  late final _camera = MobileScannerController(
    formats: widget.qr ? const [BarcodeFormat.qrCode] : const [BarcodeFormat.code128, BarcodeFormat.ean13, BarcodeFormat.ean8],
    detectionSpeed: DetectionSpeed.normal,
  );

  @override
  void dispose() {
    _camera.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        MobileScanner(
          controller: _camera,
          onDetect: (capture) {
            for (final barcode in capture.barcodes) {
              final value = barcode.rawValue;
              if (value != null && value.isNotEmpty) widget.onCode(value);
            }
          },
          errorBuilder: (context, error) => const ColoredBox(
            color: Colors.white,
            child: Padding(padding: EdgeInsets.all(12), child: FailureBox(failure: AppFailure.cameraDenied)),
          ),
        ),
        // Linha guia: o código comprido do DANFE precisa caber inteiro na largura.
        if (!widget.qr) const Center(child: FractionallySizedBox(widthFactor: 0.92, child: Divider(color: Colors.redAccent, thickness: 2))),
        Positioned(
          right: 4,
          bottom: 4,
          child: IconButton.filledTonal(
            tooltip: 'Lanterna',
            onPressed: _camera.toggleTorch,
            icon: const Icon(Icons.flashlight_on_outlined),
          ),
        ),
      ],
    );
  }
}
