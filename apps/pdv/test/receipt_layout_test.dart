import 'dart:typed_data';

import 'package:farmaerp_pdv/pos/credit_engine.dart';
import 'package:farmaerp_pdv/pos/receipt.dart';
import 'package:farmaerp_pdv/pos/receipt_raster.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Layout do cupom: itens em colunas numa linha só, nenhuma linha quebrada (a que não cabe sai na
// letra menor) e o QR Code com os dados da nota ao lado (imagem na térmica).

ReceiptItem item(String code, String name, {int qty = 1000, int unit = 2384, int discount = 0, bool byWeight = false}) => (
  code: code,
  name: name,
  quantityMilli: qty,
  byWeight: byWeight,
  unitPriceCents: unit,
  discountCents: discount,
  totalCents: ((unit * qty) / 1000).round() - discount,
);

/// Fonte da térmica escolhida (último ESC M) antes do texto: 'A' (normal) ou 'B' (menor).
String fontBefore(String escPos, String text) {
  final at = escPos.indexOf(text);
  expect(at, greaterThanOrEqualTo(0), reason: 'sem "$text" no cupom');
  final command = escPos.lastIndexOf(String.fromCharCodes([0x1B, 0x4D]), at);
  return escPos.codeUnitAt(command + 2) == 1 ? 'B' : 'A';
}

void main() {
  tearDown(() => setReceiptWidth(48));

  test('descrição com no máximo 15 caracteres, terminando em "..." quando corta', () {
    expect(receiptName('STILGRIP CHA 5 ENV 5G', 15), 'STILGRIP CHA...');
    expect(receiptName('STILGRIP CHA 5 ENV 5G', 15).length, 15);
    expect(receiptName('DIPIRONA 500MG', 15), 'DIPIRONA 500MG');
    expect(receiptName('ABCDEFGHIJ', 8), 'ABCDE...');
    expect(receiptName('ABCDEFGHIJ', 3), 'ABC');
  });

  test('itens na fonte B: cabeçalho acima da linha tracejada, tudo numa linha e a descrição com o que sobra', () {
    final lines = receiptItemTable([
      item('523', 'STILGRIP CHA 5 ENV 5G'),
      item('77', 'DIPIRONA', qty: 2000, unit: 1000, discount: 300),
      item('9', 'SORO', qty: 1500, unit: 999),
    ]);
    final texts = lines.map((line) => line.text).toList();
    expect(texts, [
      '# CÓD DESCRIÇÃO                         QTD  UNIT DESC TOTAL',
      '------------------------------------------------------------',
      '1 523 STILGRIP CHA 5 ENV 5G               1 23,84      23,84',
      '2 77  DIPIRONA                            2 10,00 3,00 17,00',
      '3 9   SORO                              1,5  9,99      14,99',
    ]);
    expect(lines.every((line) => line.small && line.text.length == receiptBodyWidth), isTrue);
  });

  test('valores grandes encurtam a descrição; sem espaço para 5 letras, encurta o código e nunca os valores', () {
    final tight = receiptItemTable([item('1234567', 'MEDICAMENTO DE NOME LONGO E COMPRIDO', unit: 123456, discount: 12345)]);
    final row = tight[2].text;
    expect(row.length, receiptBodyWidth);
    expect(row, contains(' MEDICAMENTO DE NOM... '));
    expect(row, endsWith(' 1.111,11'));
    // Bobina de 42 (52 colunas na fonte B): código de 14 letras da nota, quantidade e valores grandes.
    setReceiptWidth(42);
    final huge = receiptItemTable([item('78912345678901', 'DIPIRONA SODICA 500MG', qty: 100000, unit: 123456, discount: 12345)]);
    expect(huge[2].text.length, receiptBodyWidth);
    expect(huge[2].text, startsWith('1 7891234567890 DI... '));
    expect(huge[2].text, endsWith(' 123.332,55'));
    expect(huge.every((line) => line.text.length == 52 && line.small), isTrue);
  });

  test('ESC/POS: corpo na fonte B; destaque na A e, se não couber, na B inteiro; acima de 60 é cortada', () {
    final long = 'Rua Doutor Bley Zornig, 314, Boqueirão, Curitiba, PR';
    expect(long.length, greaterThan(receiptWidth));
    final bytes = encodeEscPos([
      ReceiptLine(long, center: true),
      const ReceiptLine('curta'),
      const ReceiptLine('TOTAL', bold: true, strong: true),
      ReceiptLine('T' * (receiptWidth + 1), strong: true),
    ]);
    final text = String.fromCharCodes(bytes);
    expect(fontBefore(text, 'Rua Doutor'), 'B');
    expect(fontBefore(text, 'curta'), 'B');
    expect(fontBefore(text, 'TOTAL'), 'A');
    expect(fontBefore(text, 'T' * (receiptWidth + 1)), 'B');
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
    expect(receiptPrinterWidth, 42);
    expect(receiptWidth, 40); // 42 menos a borda de 1 coluna de cada lado
    expect(receiptSmallWidth, 52); // 56 menos 2 de cada lado
    expect(receiptLargeWidth, 19);
    expect(receiptDots, 504);
    final lines = receiptItemTable([
      item('523', 'STILGRIP CHA 5 ENV 5G'),
      item('44', 'DIPIRONA 500MG', qty: 2000, discount: 300),
    ]);
    expect(receiptBodyWidth, 52);
    expect(lines[1].text, '-' * 52);
    expect(lines.every((line) => line.text.length == 52 && line.small), isTrue);
    // Destaque de 45 letras não cabe em 40: sai na fonte B, inteiro; acima de 52 é cortada.
    final title = 'COMPROVANTE DE VENDA - NÃO É DOCUMENTO FISCAL';
    expect(ReceiptLine(title, bold: true, strong: true).small, isTrue);
    final cut = String.fromCharCodes(encodeEscPos([ReceiptLine('X' * 70)]));
    expect(cut, contains('X' * 52));
    expect(cut, isNot(contains('X' * 53)));
    setReceiptWidth(30); // largura desconhecida: volta ao padrão
    expect(receiptPrinterWidth, 48);
    expect(receiptWidth, 46);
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

  // Borda dos dois lados e letra um ponto menor (pedido de 17/12): a térmica só tem a fonte A (12
  // pontos por letra) e a B (9); a borda tira 1 coluna de cada lado na A (2 na B) e as colunas
  // continuam sem quebrar linha. No PDF e no bloco do QR, a letra é um ponto menor.
  for (final columns in receiptWidthChoices) {
    test('borda dos dois lados na bobina de $columns colunas: linha à esquerda começa depois da borda', () {
      setReceiptWidth(columns);
      final usable = columns - 2;
      expect(receiptWidth, usable);
      // O título do DANFE NFC-e continua na fonte normal, nas duas linhas (destaque).
      expect(danfeNfceTitle.every((line) => !line.small), isTrue);
      final rule = '-' * receiptBodyWidth;
      final total = 'T' * receiptWidth;
      final bytes = String.fromCharCodes(encodeEscPos([
        ReceiptLine(rule),
        ReceiptLine(total, bold: true, strong: true),
        const ReceiptLine('Centralizada', center: true),
        const ReceiptLine('INVERTIDA', inverse: true),
      ]));
      final off = String.fromCharCodes([0x1D, 0x42, 0]);
      // Corpo na fonte B: 2 espaços de borda (18 pontos de cada lado: 2 + 60 + 2 = 64; 2 + 52 + 2 = 56).
      expect(bytes, contains('$off  $rule\n'));
      expect(2 + rule.length + 2, columns * 4 ~/ 3);
      // Destaque na fonte A: 1 espaço de borda (12 pontos); a linha útil + borda dos dois lados = a bobina.
      expect(bytes, contains('$off $total\n'));
      expect(1 + total.length + 1, columns);
      // O destaque e o corpo terminam quase no mesmo ponto (até 6 pontos de diferença).
      expect((12 + receiptWidth * 12) - (18 + receiptBodyWidth * 9), inInclusiveRange(0, 6));
      // Centralizada: sem espaço na frente (a impressora centraliza dentro da bobina inteira).
      expect(bytes, contains('${off}Centralizada\n'));
      // Letra branca no fundo preto só depois da borda: a borda fica branca.
      expect(bytes, contains('$off  ${String.fromCharCodes([0x1D, 0x42, 1])}INVERTIDA\n'));
    });

    test('itens na bobina de $columns colunas continuam numa linha só, na fonte B, dentro da borda', () {
      setReceiptWidth(columns);
      final lines = receiptItemTable([
        item('523', 'STILGRIP CHA 5 ENV 5G'),
        item('7891234', 'DIPIRONA SODICA 500MG', qty: 2000, unit: 12990, discount: 300),
        item('9', 'SORO', qty: 1500, unit: 999),
      ]);
      expect(lines.every((line) => line.text.length == receiptBodyWidth && line.small), isTrue);
      expect(lines[1].text, '-' * receiptBodyWidth);
      // A descrição usa o espaço que sobrou (antes, no máximo 15 letras).
      expect(lines[3].text, contains(columns == 48 ? ' DIPIRONA SODICA 500MG ' : ' DIPIRONA SODICA... '));
      final bytes = String.fromCharCodes(encodeEscPos(lines));
      for (final line in lines) {
        expect(bytes, contains('  ${line.text.replaceAll('Ó', String.fromCharCode(0x9F)).replaceAll('Ç', String.fromCharCode(0x80)).replaceAll('Ã', String.fromCharCode(0x8E))}\n'));
      }
      expect(fontBefore(bytes, lines[2].text), 'B');
    });

    test('cupons de caixa na bobina de $columns colunas: corpo na fonte B, loja, título e valores na A', () {
      setReceiptWidth(columns);
      const fiscal = {'company': {'trade_name': 'Farmácia Teste'}, 'branch': {'name': 'Centro'}};
      final at = DateTime(2026, 12, 17, 10, 5);
      const state = InstallmentState(
        id: 'a', dueDate: '2026-12-10', amountCents: 40000, principalOpenCents: 40000, feeBaseCents: 40000, feePaidCents: 0,
        interestOpenCents: 0, accruedUntil: '2026-12-10', lines: [(line: 1, amountCents: 40000, openCents: 40000)],
      );
      final plan = creditReceiptPlan(
        const [state], const [(installmentId: 'a', line: null)], 15000, '2026-12-17',
        const CreditPolicy(lateFeeHundredths: 200, monthlyInterestHundredths: 100, amortizationMinHundredths: 1000),
        const CreditTerms(dueMode: 'closing', closingDay: 25, dueDay: 10, intervalDays: 30),
        waiveFee: true, discountCents: 1000, roundingCents: 93,
      );
      final credit = buildCreditPaymentReceipt(
        fiscal: fiscal, customerName: 'Maria', customerCode: 12, plan: plan,
        payments: [(label: 'Dinheiro', amountCents: 10000), (label: 'Cartão de crédito', amountCents: 5000)], changeCents: 500,
        releasedBy: const ['Gerente com um nome bem comprido da Silva Sauro', 'Outra pessoa de nome comprido'], remainingCents: 30000, nextDue: [(dueDate: '2027-01-10', openCents: 10000)],
        operatorName: 'Ana', at: at, terminalNumber: 1,
      );
      final returned = buildReturnReceipt(
        fiscal: fiscal, code: 'D1-000001', saleCode: '1-000008', items: [(name: 'DIPIRONA 500MG', quantityMilli: 1000, byWeight: false, amountCents: 1290)],
        totalCents: 1290, destination: 'cash', reason: 'Troca', operatorName: 'Ana', at: at, terminalNumber: 1,
      );
      final cash = buildCashMovementReceipt(
        fiscal: fiscal, withdrawal: true, amountCents: 5000, reason: 'Envelope', operatorName: 'Ana', at: at, terminalNumber: 1,
      );
      for (final lines in [credit, returned, cash]) {
        final texts = lines.where((line) => !line.barcode).toList();
        // Só o destaque fica na fonte A, e cabe nela; o resto é corpo, na B, dentro da largura dela.
        expect(texts.where((line) => !line.small).every((line) => line.strong && line.text.length <= receiptWidth), isTrue);
        expect(texts.where((line) => line.small).every((line) => line.text.length <= receiptBodyWidth), isTrue);
        expect(texts.where((line) => line.text.startsWith('---')).every((line) => line.text.length == receiptBodyWidth), isTrue);
        expect(texts.first.small, isFalse); // nome da loja
      }
      expect(credit.map((line) => line.text).join('\n'), allOf([
        contains('Multa retirada'), contains('Desconto'), contains('Arredondamento'), contains('Total a pagar'),
        contains('Vencimento 10/12/2026 passa para 10/01/2027'), contains('Cartão de crédito'),
      ]));
      final bytes = String.fromCharCodes(encodeEscPos(credit));
      expect(fontBefore(bytes, 'Valor recebido'), 'A');
      expect(fontBefore(bytes, 'Troco'), 'A');
      expect(fontBefore(bytes, 'Cliente: 12 Maria'), 'B');
      expect(fontBefore(bytes, 'Multa retirada'), 'B');
      // Valores em duas colunas terminam na borda da sua fonte.
      expect(credit.firstWhere((line) => line.text.startsWith('Valor recebido')).text.length, receiptWidth);
      expect(credit.firstWhere((line) => line.text.startsWith('Multa retirada')).text.length, receiptBodyWidth);
      expect(fontBefore(String.fromCharCodes(encodeEscPos(returned)), 'TOTAL DEVOLVIDO'), 'A');
      expect(fontBefore(String.fromCharCodes(encodeEscPos(returned)), 'DIPIRONA 500MG'), 'B');
      expect(fontBefore(String.fromCharCodes(encodeEscPos(cash)), 'SANGRIA'), 'A');
      expect(fontBefore(String.fromCharCodes(encodeEscPos(cash)), 'Motivo: Envelope'), 'B');
    });
  }

  testWidgets('bloco do QR: borda branca dos dois lados (12 pontos), sem tinta nela', (tester) async {
    final image = (await tester.runAsync(() => renderQrBlock(const ReceiptLine.qrBlock('https://consulta/qr?p=35261211222333000181650010000000421', [
      ReceiptLine('NFC-e nº 42 Série 1 26/11/2026 15:00:00 com texto bem comprido para encher a linha', center: true),
    ]))))!;
    int blackIn(int fromColumn, int toColumn) {
      var count = 0;
      for (var row = 0; row < image.height; row += 1) {
        for (var column = fromColumn; column < toColumn; column += 1) {
          if (image.bits[row * (image.width ~/ 8) + (column >> 3)] & (0x80 >> (column & 7)) != 0) count += 1;
        }
      }
      return count;
    }

    expect(image.width, receiptDots);
    expect(blackIn(0, 12), 0);
    expect(blackIn(image.width - 12, image.width), 0);
    expect(blackIn(12, 212), greaterThan(5000)); // o QR começa depois da borda
  });
}
