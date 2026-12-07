import 'package:barcode/barcode.dart';
import 'package:flutter/material.dart';

/// QR Code preto no fundo branco, com margem: lê bem mesmo no tema escuro.
class QrCodeView extends StatelessWidget {
  const QrCodeView(this.text, {super.key, this.size = 260});

  final String text;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    color: Colors.white,
    padding: const EdgeInsets.all(12),
    child: CustomPaint(size: Size.square(size), painter: QrPainter(text)),
  );
}

class QrPainter extends CustomPainter {
  QrPainter(this.text);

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
  bool shouldRepaint(QrPainter old) => old.text != text;
}
