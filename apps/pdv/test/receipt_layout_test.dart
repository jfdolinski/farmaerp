import 'dart:typed_data';

import 'package:farmaerp_pdv/pos/receipt.dart';
import 'package:farmaerp_pdv/pos/receipt_raster.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Layout do cupom: itens em colunas numa linha só, nenhuma linha quebrada (a que não cabe sai na
// letra menor) e o QR Code com os dados da nota ao lado (imagem na térmica).

ReceiptItem item(String code, String name, {int qty = 1000, int unit = 2384, int discount = 0}) => (
  code: code,
  name: name,
  quantityMilli: qty,
  unitPriceCents: unit,
  discountCents: discount,
  totalCents: ((unit * qty) / 1000).round() - discount,
);

void main() {
  tearDown(() => setReceiptWidth(48));

  test('descrição com no máximo 15 caracteres, terminando em "..." quando corta', () {
    expect(receiptName('STILGRIP CHA 5 ENV 5G', 15), 'STILGRIP CHA...');
    expect(receiptName('STILGRIP CHA 5 ENV 5G', 15).length, 15);
    expect(receiptName('DIPIRONA 500MG', 15), 'DIPIRONA 500MG');
    expect(receiptName('ABCDEFGHIJ', 8), 'ABCDE...');
    expect(receiptName('ABCDEFGHIJ', 3), 'ABC');
  });

  test('itens: cabeçalho acima da linha tracejada e tudo numa linha, com o desconto na coluna DESC', () {
    final lines = receiptItemTable([
      item('523', 'STILGRIP CHA 5 ENV 5G'),
      item('77', 'DIPIRONA', qty: 2000, unit: 1000, discount: 300),
      item('9', 'SORO', qty: 1500, unit: 999),
    ]);
    final texts = lines.map((line) => line.text).toList();
    expect(texts, [
      '# CÓD DESCRIÇÃO             QTD  UNIT DESC TOTAL',
      '------------------------------------------------',
      '1 523 STILGRIP CHA...         1 23,84      23,84',
      '2 77  DIPIRONA                2 10,00 3,00 17,00',
      '3 9   SORO                  1,5  9,99      14,99',
    ]);
    expect(lines.every((line) => !line.small), isTrue);
  });

  test('valores grandes encurtam a descrição; sem espaço nem para 5 letras, a linha sai na letra menor', () {
    final tight = receiptItemTable([item('1234567', 'MEDICAMENTO DE NOME LONGO', unit: 123456, discount: 12345)]);
    final row = tight[2].text;
    expect(row.length, receiptWidth);
    expect(row, contains(' MEDICA... '));
    expect(tight[2].small, isFalse);
    final huge = receiptItemTable([item('123456789012', 'MEDICAMENTO', qty: 1000000, unit: 123456789, discount: 12345678)]);
    expect(huge[2].text.length, greaterThan(receiptWidth));
    expect(huge[2].small, isTrue);
    expect(huge[2].text, contains('ME...'));
  });

  test('ESC/POS: linha longa sai inteira na fonte B; acima de 64 colunas é cortada, nunca quebrada', () {
    final long = 'Rua Doutor Bley Zornig, 314, Boqueirão, Curitiba, PR';
    expect(long.length, greaterThan(receiptWidth));
    final bytes = encodeEscPos([ReceiptLine(long, center: true), const ReceiptLine('curta')]);
    // Fonte B (ESC M 1) antes da longa, fonte A (ESC M 0) antes da curta.
    final text = String.fromCharCodes(bytes);
    expect(text.indexOf(String.fromCharCodes([0x1B, 0x4D, 1])), lessThan(text.indexOf('Rua Doutor')));
    expect(text.indexOf(String.fromCharCodes([0x1B, 0x4D, 0])), greaterThan(text.indexOf('Rua Doutor')));
    // Uma quebra de linha só para a linha longa.
    expect(text.substring(text.indexOf('Rua Doutor')).indexOf('\n'), long.length);
    final tooLong = 'X' * 70;
    final cut = String.fromCharCodes(encodeEscPos([ReceiptLine(tooLong)]));
    expect(cut, contains('X' * receiptSmallWidth));
    expect(cut, isNot(contains('X' * (receiptSmallWidth + 1))));
  });

  test('ESC/POS: o bloco do QR sai como imagem (GS v 0); sem a imagem, o texto e o QR embaixo', () {
    const block = ReceiptLine.qrBlock('https://consulta/qr?p=1', [ReceiptLine('NFC-e nº 1 Série 1', center: true)]);
    final image = MonoImage(width: 16, height: 2, bits: Uint8List.fromList([0xFF, 0x00, 0x0F, 0xF0]));
    final withImage = encodeEscPos(const [block], images: {0: image});
    expect(withImage, containsAllInOrder([0x1D, 0x76, 0x30, 0x00, 2, 0, 2, 0, 0xFF, 0x00, 0x0F, 0xF0]));
    expect(String.fromCharCodes(withImage), isNot(contains('NFC-e')));
    final fallback = String.fromCharCodes(encodeEscPos(const [block]));
    expect(fallback, contains('NFC-e'));
    expect(fallback, contains(String.fromCharCodes([0x1D, 0x28, 0x6B]))); // QR nativo
    expect(receiptTexts(const [block]), ['NFC-e nº 1 Série 1']);
  });

  testWidgets('imagem do bloco: QR à esquerda e o texto à direita, na largura da bobina', (tester) async {
    final image = (await tester.runAsync(() => renderQrBlock(const ReceiptLine.qrBlock('https://consulta/qr?p=35261211222333000181650010000000421', [
      ReceiptLine('EMITIDA EM AMBIENTE DE HOMOLOGAÇÃO', bold: true, center: true),
      ReceiptLine('NFC-e nº 42 Série 1 26/11/2026 15:00:00', center: true),
      ReceiptLine('4126 1211 3317 9700 0126 6599', center: true),
    ]))))!;
    expect(image.width, receiptDots);
    expect(image.height, greaterThanOrEqualTo(200));
    expect(image.bits.length, image.width ~/ 8 * image.height);
    int blackIn(int fromColumn, int toColumn) {
      var count = 0;
      for (var row = 0; row < image.height; row += 1) {
        for (var column = fromColumn; column < toColumn; column += 1) {
          if (image.bits[row * (image.width ~/ 8) + (column >> 3)] & (0x80 >> (column & 7)) != 0) count += 1;
        }
      }
      return count;
    }

    // O QR ocupa a esquerda (muito preto); o texto, a direita (algum preto).
    expect(blackIn(0, 200), greaterThan(5000));
    expect(blackIn(216, receiptDots), greaterThan(0));
  });

  test('bobina de 42 colunas: tracejado, itens e fonte menor acompanham a largura', () {
    setReceiptWidth(42);
    expect(receiptWidth, 42);
    expect(receiptSmallWidth, 56);
    expect(receiptDots, 504);
    final lines = receiptItemTable([
      item('523', 'STILGRIP CHA 5 ENV 5G'),
      item('44', 'DIPIRONA 500MG', qty: 2000, discount: 300),
    ]);
    expect(lines[1].text, '-' * 42);
    expect(lines.every((line) => line.text.length == 42 && !line.small), isTrue);
    // Linha de 44 letras não cabe em 42: sai na fonte B, inteira; acima de 56 é cortada.
    final title = 'COMPROVANTE DE VENDA - NÃO É DOCUMENTO FISCAL';
    expect(ReceiptLine(title).small, isTrue);
    final cut = String.fromCharCodes(encodeEscPos([ReceiptLine('X' * 70)]));
    expect(cut, contains('X' * 56));
    expect(cut, isNot(contains('X' * 57)));
    setReceiptWidth(30); // largura desconhecida: volta ao padrão
    expect(receiptWidth, 48);
  });

  testWidgets('janela da impressora: devolve a impressora e a largura escolhida', (tester) async {
    ({String printer, int columns})? choice;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => choice = await choosePrinter(context, printers: ['Térmica'], current: 'pdf'),
          child: const Text('abrir'),
        ),
      ),
    ));
    await tester.tap(find.text('abrir'));
    await tester.pumpAndSettle();
    expect(find.text('48 COLUNAS (PADRÃO)'), findsOneWidget);
    await tester.tap(find.text('42 COLUNAS'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('TÉRMICA (TÉRMICA ESC/POS)'));
    await tester.pumpAndSettle();
    expect(choice, (printer: 'escpos:Térmica', columns: 42));
  });
}
