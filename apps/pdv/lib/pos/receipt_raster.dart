import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:barcode/barcode.dart';

import 'receipt.dart';

/// Pontos da bobina inteira: 12 por coluna da fonte normal (576 em 48 colunas, 504 em 42).
int get receiptDots => receiptPrinterWidth * 12;

/// Borda branca dos dois lados do bloco, a mesma do texto (uma coluna da fonte normal).
const _margin = receiptMarginColumns * 12;

/// Lado do QR Code na imagem: 200 pontos, uns 25 mm (o mínimo do DANFE NFC-e).
const _qrDots = 200;
const _gap = 8;

/// Letra das linhas ao lado do QR: começa um ponto abaixo do tamanho da fonte da linha e diminui até
/// caber. Courier tem 0,6 do tamanho por letra: a fonte A (12 pontos) é o tamanho 20 e a B (9
/// pontos, a do corpo), o 15; o destaque começa em 19 e o corpo em 14 (uns 25% menor).
const _maxFont = 19.0;
const _bodyFont = 14.0;
const _minFont = 10.0;

/// Fonte de largura fixa do Windows (a mesma família do cupom).
const _fontFamily = 'Courier New';

ui.Paragraph _paragraph(ReceiptLine line, double size, double width) {
  final builder = ui.ParagraphBuilder(ui.ParagraphStyle(
    textAlign: line.center ? ui.TextAlign.center : ui.TextAlign.left,
    maxLines: 1,
    fontFamily: _fontFamily,
    fontSize: size,
    fontWeight: line.bold ? ui.FontWeight.bold : ui.FontWeight.normal,
  ))
    ..pushStyle(ui.TextStyle(color: const ui.Color(0xFF000000), fontFamily: _fontFamily, fontSize: size,
        fontWeight: line.bold ? ui.FontWeight.bold : ui.FontWeight.normal))
    ..addText(line.text);
  return builder.build()..layout(ui.ParagraphConstraints(width: width));
}

/// A linha no maior tamanho de letra que cabe na largura, sem quebrar.
ui.Paragraph _fitted(ReceiptLine line, double width) {
  for (var size = line.small ? _bodyFont : _maxFont; size > _minFont; size -= 1) {
    final paragraph = _paragraph(line, size, width);
    if (paragraph.maxIntrinsicWidth <= width && !paragraph.didExceedMaxLines) return paragraph;
  }
  return _paragraph(line, _minFont, width);
}

/// Bloco fiscal da NFC-e como imagem de 1 bit: o QR Code à esquerda e as linhas [ReceiptLine.side]
/// à direita, centralizados na altura. É assim que a térmica imprime o texto ao lado do QR.
Future<MonoImage> renderQrBlock(ReceiptLine block, {int? width}) async {
  width ??= receiptDots;
  const qrLeft = _margin;
  const textLeft = qrLeft + _qrDots + _gap;
  final textWidth = (width - textLeft - _margin).toDouble();
  final paragraphs = [for (final line in block.side) _fitted(line, textWidth)];
  final textHeight = paragraphs.fold<double>(0, (sum, paragraph) => sum + paragraph.height);
  final height = (textHeight.ceil() > _qrDots ? textHeight.ceil() : _qrDots) + 8;

  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()), ui.Paint()..color = const ui.Color(0xFFFFFFFF));
  final black = ui.Paint()
    ..color = const ui.Color(0xFF000000)
    ..isAntiAlias = false;
  final qrTop = (height - _qrDots) / 2;
  for (final element in Barcode.qrCode(errorCorrectLevel: BarcodeQRCorrectionLevel.medium)
      .make(block.text, width: _qrDots.toDouble(), height: _qrDots.toDouble(), drawText: false)) {
    if (element is BarcodeBar && element.black) {
      // Módulos em pontos inteiros: sem frestas entre eles na térmica.
      canvas.drawRect(
        ui.Rect.fromLTRB((qrLeft + element.left).floorToDouble(), (qrTop + element.top).floorToDouble(), (qrLeft + element.left + element.width).ceilToDouble(),
            (qrTop + element.top + element.height).ceilToDouble()),
        black,
      );
    }
  }
  var y = (height - textHeight) / 2;
  for (final paragraph in paragraphs) {
    canvas.drawParagraph(paragraph, ui.Offset(textLeft.toDouble(), y));
    y += paragraph.height;
  }
  return _mono(recorder, width, height);
}

/// Lado do QR Code sozinho (o do cupom do Pix): até 300 pontos (uns 37 mm), sempre um número inteiro
/// de pontos por módulo, para o celular ler mesmo o código longo do Pix.
const _bigQrDots = 300;

/// QR Code sozinho, grande e centralizado na bobina, como imagem de 1 bit.
Future<MonoImage> renderQrImage(String text, {int? width}) async {
  width ??= receiptDots;
  final qr = Barcode.qrCode(errorCorrectLevel: BarcodeQRCorrectionLevel.medium);
  // Módulos por lado: cada barra tem a altura de um módulo.
  final probe = qr.make(text, width: 1000, height: 1000, drawText: false).whereType<BarcodeBar>().first;
  final modules = (1000 / probe.height).round();
  final room = width - 2 * _margin;
  final scale = (_bigQrDots < room ? _bigQrDots : room) ~/ modules;
  final side = modules * (scale < 1 ? 1 : scale);
  final height = side + 16;
  final left = ((width - side) ~/ 2).toDouble();
  const top = 8.0;

  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()), ui.Paint()..color = const ui.Color(0xFFFFFFFF));
  final black = ui.Paint()
    ..color = const ui.Color(0xFF000000)
    ..isAntiAlias = false;
  for (final element in qr.make(text, width: side.toDouble(), height: side.toDouble(), drawText: false)) {
    if (element is BarcodeBar && element.black) {
      canvas.drawRect(
        ui.Rect.fromLTRB((left + element.left).roundToDouble(), (top + element.top).roundToDouble(),
            (left + element.left + element.width).roundToDouble(), (top + element.top + element.height).roundToDouble()),
        black,
      );
    }
  }
  return _mono(recorder, width, height);
}

/// O desenho como imagem de 1 bit.
Future<MonoImage> _mono(ui.PictureRecorder recorder, int width, int height) async {
  final image = await recorder.endRecording().toImage(width, height);
  final rgba = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  image.dispose();
  final rowBytes = width ~/ 8;
  final bits = Uint8List(rowBytes * height);
  for (var row = 0; row < height; row += 1) {
    for (var column = 0; column < width; column += 1) {
      final offset = (row * width + column) * 4;
      final luminance = (rgba.getUint8(offset) * 299 + rgba.getUint8(offset + 1) * 587 + rgba.getUint8(offset + 2) * 114) ~/ 1000;
      // Limite acima do meio: o traço fino da letra pequena engrossa e sai legível na térmica.
      if (luminance < 170) bits[row * rowBytes + (column >> 3)] |= 0x80 >> (column & 7);
    }
  }
  return MonoImage(width: width, height: height, bits: bits);
}

/// ESC/POS do comprovante com o QR Code (com o texto ao lado ou sozinho) já em imagem.
Future<Uint8List> escPosWithImages(List<ReceiptLine> lines) async {
  final images = <int, MonoImage>{
    for (final (index, line) in lines.indexed)
      if (line.qr) index: line.side.isNotEmpty ? await renderQrBlock(line) : await renderQrImage(line.text),
  };
  return encodeEscPos(lines, images: images);
}
