import 'dart:typed_data';

import 'package:zxing_lib/common.dart';
import 'package:zxing_lib/zxing.dart';

/// Imagem crua (RGB, 3 bytes por ponto) para procurar um código.
typedef CodeFrame = ({int width, int height, Uint8List rgb});

/// Código achado na imagem. [matrix]: QR Code, que tem correção de erros própria.
typedef FoundCode = ({String text, bool matrix});

const _formats = [BarcodeFormat.ean13, BarcodeFormat.ean8, BarcodeFormat.upcA, BarcodeFormat.code128, BarcodeFormat.qrCode];

/// Procura um código de barras ou QR Code na imagem, deitado ou em pé. Demora alguns milésimos: fora
/// dos testes, roda em outro isolate para não travar a tela.
FoundCode? decodeCodeFrame(CodeFrame frame) {
  final (:width, :height, :rgb) = frame;
  if (width <= 0 || height <= 0 || rgb.length < width * height * 3) return null;
  final gray = Uint8List(width * height);
  for (var i = 0, p = 0; i < gray.length; i += 1, p += 3) {
    gray[i] = (rgb[p] + 2 * rgb[p + 1] + rgb[p + 2]) >> 2;
  }
  final found = _decode(gray, width, height);
  if (found != null) return found;
  // Código em pé: a imagem virada de lado.
  final turned = Uint8List(gray.length);
  for (var y = 0; y < height; y += 1) {
    for (var x = 0; x < width; x += 1) {
      turned[x * height + (height - 1 - y)] = gray[y * width + x];
    }
  }
  return _decode(turned, height, width);
}

FoundCode? _decode(Uint8List gray, int width, int height) {
  try {
    final result = MultiFormatReader().decode(
      BinaryBitmap(HybridBinarizer(RGBLuminanceSource.orig(width, height, gray))),
      const DecodeHint(possibleFormats: _formats, tryHarder: true),
    );
    final text = result.text.trim();
    return text.isEmpty ? null : (text: text, matrix: result.barcodeFormat == BarcodeFormat.qrCode);
  } on Object {
    // Nada nesta imagem (ou só um pedaço do código): a próxima resolve.
    return null;
  }
}
