import 'dart:io';
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:print_share/print_share.dart' show QueueJob;
import 'package:xml/xml.dart';

import '../local/local_database.dart' show LocalNfce;
import 'cart.dart';
import 'credit_engine.dart';
import 'money.dart';
import 'sale_coupon.dart';
import 'scan_code.dart';

/// Larguras de bobina aceitas, em colunas da fonte normal: 48 (o comum na bobina de 80 mm) ou 42
/// (térmicas com área de impressão menor).
const receiptWidthChoices = [48, 42];

int _receiptWidth = 48;

/// Colunas da impressora na fonte normal (48 ou 42), como configurado no terminal: a largura inteira
/// da bobina, com a borda.
int get receiptPrinterWidth => _receiptWidth;

/// Borda branca dos dois lados do cupom, em colunas de cada fonte: 1 na normal (12 pontos), 2 na
/// menor (18 pontos) e 1 na grande (24 pontos). Na térmica, a linha alinhada à esquerda começa
/// depois dela; a centralizada já sobra dos dois lados, porque nunca passa da largura útil.
const receiptMarginColumns = 1;
const receiptSmallMarginColumns = 2;

/// Colunas úteis na fonte normal (dentro da borda): 46 na bobina de 48 colunas, 40 na de 42.
int get receiptWidth => _receiptWidth - 2 * receiptMarginColumns;

/// Colunas úteis na letra menor (fonte B da térmica): 60 na bobina de 48 colunas, 52 na de 42.
/// O corpo de todos os cupons sai nela; o destaque que não cabe em [receiptWidth] também, inteiro:
/// o comprovante nunca quebra uma linha para caber.
int get receiptSmallWidth => _receiptWidth * 4 ~/ 3 - 2 * receiptSmallMarginColumns;

/// Colunas do corpo do cupom (fonte B, pedido de 17/12): tracejados, duas colunas, itens e textos.
int get receiptBodyWidth => receiptSmallWidth;

/// Ajusta o comprovante à largura da impressora. Valor fora de [receiptWidthChoices] vira 48.
void setReceiptWidth(int columns) => _receiptWidth = receiptWidthChoices.contains(columns) ? columns : 48;

/// Linha do comprovante, com destaque opcional. [barcode] imprime o texto como código de barras
/// (Code 128), centralizado e com o texto embaixo (sem ele com [barcodeText] falso: dado pessoal).
class ReceiptLine {
  const ReceiptLine(this.text, {this.bold = false, this.center = false, this.large = false, this.inverse = false, this.strong = false})
      : barcode = false, barcodeText = true, qr = false, side = const [];
  const ReceiptLine.barcode(this.text, {this.barcodeText = true})
      : bold = false, center = true, barcode = true, qr = false, side = const [], large = false, inverse = false, strong = false;

  /// QR Code (o da consulta da NFC-e).
  const ReceiptLine.qr(this.text)
      : bold = false, center = true, barcode = false, barcodeText = true, qr = true, side = const [], large = false, inverse = false, strong = false;

  /// QR Code à esquerda e as linhas [side] à direita (bloco fiscal do DANFE NFC-e). Na térmica o
  /// bloco sai como imagem; cada linha do lado diminui a letra até caber.
  const ReceiptLine.qrBlock(this.text, this.side)
      : bold = false, center = true, barcode = false, barcodeText = true, qr = true, large = false, inverse = false, strong = false;

  final String text;
  final bool bold;
  final bool center;
  final bool barcode;

  /// O código de barras sai com o texto embaixo (falso: só as barras, como no CPF do cupom de conferência).
  final bool barcodeText;
  final bool qr;

  /// Letra 100% maior (dobro da largura e da altura): cabem [receiptLargeWidth] colunas.
  final bool large;

  /// Letra branca sobre fundo preto.
  final bool inverse;

  /// Linhas ao lado do QR Code (vazio: QR sozinho).
  final List<ReceiptLine> side;

  /// Destaque (nome da loja, título do cupom, TOTAL, troco): fica na letra normal (fonte A, até
  /// [receiptWidth] colunas) enquanto o corpo sai na menor.
  final bool strong;

  /// Sai na letra menor (fonte B): o corpo inteiro do cupom e o destaque que não cabe na normal,
  /// sem quebrar.
  bool get small => !qr && !barcode && !large && (!strong || text.length > receiptWidth);
}

/// Colunas úteis na letra grande ([ReceiptLine.large], o dobro da normal): 22 na bobina de 48
/// colunas, 19 na de 42 (borda de 24 pontos dos dois lados).
int get receiptLargeWidth => (_receiptWidth - 4 * receiptMarginColumns) ~/ 2;

/// Todos os textos do comprovante, inclusive os do lado do QR Code (para conferir e testar). O código
/// de barras sem texto embaixo não entra (ele não aparece no papel).
List<String> receiptTexts(List<ReceiptLine> lines) => [
  for (final line in lines) ...[
    if (!line.qr && (!line.barcode || line.barcodeText)) line.text,
    for (final item in line.side) item.text,
  ],
];

/// Item do cupom: código, descrição, quantidade, preço, desconto e total do item.
/// Vendido por peso ([byWeight]), a quantidade sai com as três casas e o kg.
typedef ReceiptItem = ({String code, String name, int quantityMilli, bool byWeight, int unitPriceCents, int discountCents, int totalCents});

String _plainMoney(int cents) => formatCents(cents).replaceFirst('R\$', '').trim();

/// Descrição no tamanho da coluna: no máximo [max] caracteres, terminando em "..." quando corta.
String receiptName(String name, int max) {
  final text = name.trim();
  if (text.length <= max) return text;
  if (max <= 3) return text.substring(0, max);
  return '${text.substring(0, max - 3).trimRight()}...';
}

/// Itens em colunas, um por linha, na letra do corpo (fonte B): o cabeçalho, a linha tracejada e os
/// itens. As colunas de código, quantidade e valores têm a largura do maior valor; a descrição fica
/// com o que sobra da linha (com "..." quando corta). Sem espaço para 5 letras de descrição, o
/// código encurta (fica com 4 no mínimo): os valores nunca são cortados.
List<ReceiptLine> receiptItemTable(List<ReceiptItem> items) {
  String quantity(ReceiptItem item) => formatQuantity(item.quantityMilli, byWeight: item.byWeight);
  String discount(ReceiptItem item) => item.discountCents > 0 ? _plainMoney(item.discountCents) : '';
  int widest(String label, Iterable<String> values) => values.fold(label.length, (max, value) => value.length > max ? value.length : max);
  final indexWidth = widest('#', [for (var i = 1; i <= items.length; i += 1) '$i']);
  final fullCodeWidth = widest('CÓD', items.map((item) => item.code));
  final quantityWidth = widest('QTD', items.map(quantity));
  final unitWidth = widest('UNIT', items.map((item) => _plainMoney(item.unitPriceCents)));
  final discountWidth = widest('DESC', items.map(discount));
  final totalWidth = widest('TOTAL', items.map((item) => _plainMoney(item.totalCents)));
  // Código e descrição dividem o que os valores deixam.
  final rest = receiptBodyWidth - (indexWidth + quantityWidth + unitWidth + discountWidth + totalWidth + 6);
  final codeWidth = rest - fullCodeWidth >= 5 || fullCodeWidth <= 4 ? fullCodeWidth : (rest - 5).clamp(4, fullCodeWidth);
  final nameWidth = rest - codeWidth < 1 ? 1 : rest - codeWidth;
  String row(String index, String code, String name, String qty, String unit, String disc, String total) => [
    index.padRight(indexWidth),
    (code.length > codeWidth ? code.substring(0, codeWidth) : code).padRight(codeWidth),
    name.padRight(nameWidth),
    qty.padLeft(quantityWidth),
    unit.padLeft(unitWidth),
    disc.padLeft(discountWidth),
    total.padLeft(totalWidth),
  ].join(' ');
  return [
    ReceiptLine(row('#', 'CÓD', receiptName('DESCRIÇÃO', nameWidth).replaceAll('...', ''), 'QTD', 'UNIT', 'DESC', 'TOTAL')),
    ReceiptLine('-' * receiptBodyWidth),
    for (final (index, item) in items.indexed)
      ReceiptLine(row(
        '${index + 1}',
        item.code,
        receiptName(item.name, nameWidth),
        quantity(item),
        _plainMoney(item.unitPriceCents),
        discount(item),
        _plainMoney(item.totalCents),
      )),
  ];
}

String _cnpj(String? value) => value == null || value.length != 14
    ? (value ?? '')
    : '${value.substring(0, 2)}.${value.substring(2, 5)}.${value.substring(5, 8)}/${value.substring(8, 12)}-${value.substring(12)}';

/// Texto à esquerda e valor à direita, na largura do corpo (fonte B) ou, com [strong], na da letra
/// normal (destaque como o TOTAL): as duas terminam praticamente no mesmo ponto da bobina.
String _twoColumns(String left, String right, {bool strong = false}) {
  final space = (strong ? receiptWidth : receiptBodyWidth) - right.length;
  final cut = left.length > space - 1 ? left.substring(0, space - 1) : left;
  return cut.padRight(space) + right;
}

/// Destaque em duas colunas (TOTAL, troco, valor): letra normal, em negrito quando [bold].
ReceiptLine _strongTwoColumns(String left, String right, {bool bold = true}) =>
    ReceiptLine(_twoColumns(left, right, strong: true), bold: bold, strong: true);

List<String> _wrap(String text) {
  final lines = <String>[];
  var rest = text;
  while (rest.length > receiptBodyWidth) {
    var cut = rest.lastIndexOf(' ', receiptBodyWidth);
    if (cut <= 0) cut = receiptBodyWidth;
    lines.add(rest.substring(0, cut).trimRight());
    rest = rest.substring(cut).trimLeft();
  }
  lines.add(rest);
  return lines;
}

/// Partes numa linha só (separadas por " · ") quando cabem; senão, cada parte na sua linha (que,
/// com [wrap] falso, não quebra).
List<String> _joinOrSplit(List<String> parts, {bool wrap = true}) {
  final joined = parts.join(' · ');
  return joined.length <= receiptBodyWidth ? [joined] : [for (final part in parts) ...(wrap ? _wrap(part) : [part])];
}

/// Título do DANFE NFC-e, em duas linhas de propósito (como no modelo do manual). Cada uma cabe na
/// fonte normal dentro da borda, também na bobina de 42 colunas (40 úteis): é destaque.
const danfeNfceTitle = [
  ReceiptLine('DANFE NFC-e - Documento Auxiliar da', bold: true, center: true, strong: true),
  ReceiptLine('Nota Fiscal de Consumidor Eletrônica', center: true, strong: true),
];

ReceiptItem _cartItem(CartLine line) => (
  code: '${line.product.code}',
  name: line.product.name,
  quantityMilli: line.quantityMilli,
  byWeight: line.product.soldByWeight,
  unitPriceCents: line.unitPriceCents,
  discountCents: line.discountCents,
  totalCents: line.totalCents,
);

/// Comprovante não fiscal da venda. A nota fiscal fica pendente até a emissão (Etapa 8).
List<ReceiptLine> buildReceipt({
  required Map<String, dynamic>? fiscal,
  required String saleCode,
  required DateTime soldAt,
  required String operatorName,
  required Cart cart,
  required int terminalNumber,
  SaleCustomer? customer,
  int cashbackEarnedCents = 0,
  int cashbackWaitingDays = 0,
  LocalNfce? nfce,
  ({String programName, String beneficiary, String? externalId, int benefitCents})? pbm,
}) {
  final branch = (fiscal?['branch'] as Map?) ?? const {};
  final company = (fiscal?['company'] as Map?) ?? const {};
  final local = soldAt.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  final when = '${two(local.day)}/${two(local.month)}/${local.year} ${two(local.hour)}:${two(local.minute)}';
  final address = [
    branch['street'],
    branch['street_number'],
    branch['district'],
    branch['city'],
    branch['state'],
  ].where((part) => part != null && '$part'.isNotEmpty).join(', ');
  // Com nota fiscal impressa, os serviços ficam fora dela: os itens da nota primeiro e os serviços à
  // parte, com o total de cada um.
  final split = nfce != null && nfce.printable && cart.lines.any((line) => line.product.isService);
  final shown = split ? cart.lines.where((line) => !line.product.isService).toList() : cart.lines;
  final services = split ? cart.lines.where((line) => line.product.isService).toList() : const <CartLine>[];
  final table = receiptItemTable([for (final line in shown) _cartItem(line)]);

  return [
    ReceiptLine((company['trade_name'] ?? company['legal_name'] ?? '') as String, bold: true, center: true, strong: true),
    ReceiptLine('${branch['name'] ?? ''} · CNPJ ${_cnpj(branch['cnpj'] as String?)}', center: true),
    // Nenhuma linha quebra: a que não cabe sai na letra menor.
    if (address.isNotEmpty) ReceiptLine(address, center: true),
    // Papel curto: sem linhas em branco entre os blocos, e o que cabe numa linha vai junto.
    if (nfce != null && nfce.printable && !nfce.isNfe) ...danfeNfceTitle
    else
      const ReceiptLine('COMPROVANTE DE VENDA - NÃO É DOCUMENTO FISCAL', bold: true, center: true, strong: true),
    ReceiptLine(_twoColumns('Venda $saleCode', when)),
    for (final text in _joinOrSplit([
      'Caixa $terminalNumber · Operador: $operatorName',
      if (cart.seller != null && cart.seller!.name != operatorName) 'Vendedor: ${cart.seller!.name}',
    ], wrap: false))
      ReceiptLine(text),
    if (cart.quoteCode != null) ReceiptLine('Orçamento ${cart.quoteCode}'),
    if (cart.delivery != null) ReceiptLine(cart.delivery!.summary, bold: true),
    if (customer != null)
      ReceiptLine('Cliente: ${customer.name}${customer.documentMasked == null ? '' : ' · ${customer.documentMasked}'}'),
    // Itens numa linha só, com o nome das colunas acima da linha tracejada; o desconto do item vai
    // na coluna DESC.
    ...table.take(2),
    for (var index = 0; index < shown.length; index += 1) ...[
      table[index + 2],
      // Controlado: lote e receita. O documento do comprador não sai no papel.
      if (shown[index].controlled case final controlled?) ...[
        ReceiptLine(controlled.isPending
            ? '  Controlado: dados da receita pendentes'
            : '  Lote ${controlled.batch!.number} · ${controlled.form!.type.label}'
              '${controlled.form!.number.trim().isEmpty ? '' : ' nº ${controlled.form!.number.trim()}'}'),
        // Completa: quem lançou (o vendedor); pendente: o farmacêutico que liberou.
        ReceiptLine('  ${controlled.isPending ? 'Farmacêutico' : 'Responsável'}: ${controlled.pharmacistName}'),
      ],
    ],
    ReceiptLine('-' * receiptBodyWidth),
    if (split) ...[
      ReceiptLine(_twoColumns('Total da nota fiscal', formatCents(shown.fold(0, (sum, line) => sum + line.totalCents)))),
      const ReceiptLine('Serviços (fora da nota fiscal):'),
      ...receiptItemTable([for (final line in services) _cartItem(line)]).skip(2),
      ReceiptLine('-' * receiptBodyWidth),
    ],
    if (cart.discountCents > 0) ReceiptLine(_twoColumns('Descontos', '-${formatCents(cart.discountCents)}')),
    _strongTwoColumns('TOTAL', formatCents(cart.totalCents)),
    for (final payment in cart.payments) ...[
      ReceiptLine(_twoColumns(
        // Conta dividida: de quem é o pagamento ("Parte 1 de 3").
        '${payment.splitPart == null ? '' : 'Parte ${payment.splitPart} de ${payment.splitOf} · '}${switch (payment.method) {
          PaymentMethod.agreement => 'Convênio ${payment.agreementName ?? ''}',
          PaymentMethod.returnCredit => 'Crédito ${payment.returnCode ?? ''}',
          PaymentMethod.storeCredit => 'Crediário ${payment.installments?.length ?? 1}x',
          _ => payment.label,
        }}',
        formatCents(payment.amountCents),
      )),
      // Parte paga no dinheiro com troco na hora: o que a pessoa entregou e o troco dela.
      if (payment.splitChangeCents > 0)
        ReceiptLine('  Recebido ${formatCents(payment.receivedCents!)} · troco ${formatCents(payment.splitChangeCents)}'),
      if (payment.agreementRegistration != null) ReceiptLine('  Matrícula ${payment.agreementRegistration}'),
      for (final installment in payment.installments ?? const <ScheduledInstallment>[])
        // Vencimento em letra branca no fundo preto, na largura do cupom.
        ReceiptLine(
          _twoColumns(
            ' ${installment.number}/${payment.installments!.length}  VENCE ${_brDay(installment.dueDate)}',
            '${formatCents(installment.amountCents)} ',
          ),
          bold: true,
          inverse: true,
        ),
      if (payment.dependentName != null) ReceiptLine('  Comprado por ${payment.dependentName}'),
      if (payment.creditRelease != null) ReceiptLine('  Liberado por ${payment.creditRelease!.supervisorName}'),
    ],
    if (cart.changeCents > 0) _strongTwoColumns('Troco', formatCents(cart.changeCents), bold: false),
    // Comprovante do PBM: o programa, a autorização e a economia.
    if (pbm != null) ...[
      ReceiptLine('PBM ${pbm.programName}', bold: true),
      ReceiptLine(_twoColumns('Economia do programa', formatCents(pbm.benefitCents))),
      if (pbm.externalId != null) ReceiptLine('  Autorização ${pbm.externalId}'),
      ReceiptLine('  Beneficiário ${pbm.beneficiary}'),
    ],
    if (cashbackEarnedCents > 0) ...[
      _strongTwoColumns('Cashback ganho', formatCents(cashbackEarnedCents)),
      if (cashbackWaitingDays > 0) ReceiptLine('  Pode ser usado daqui a $cashbackWaitingDays dias.'),
    ],
    if (cart.payments.any((payment) => payment.method == PaymentMethod.storeCredit)) ...[
      const ReceiptLine(''),
      const ReceiptLine(''),
      const ReceiptLine('______________________________', center: true),
      ReceiptLine(customer?.name ?? 'Cliente', center: true),
      const ReceiptLine('Reconheço a compra no crediário.', center: true),
      // Lido em Receber crediário: abre as parcelas desta venda.
      ReceiptLine.barcode(saleCode),
    ],
    if (nfce != null && nfce.isNfe) ...nfeReceiptLines(nfce)
    else if (nfce != null && nfce.printable) ...nfceReceiptLines(nfce)
    else
      const ReceiptLine('Nota fiscal pendente de emissão.', center: true),
    const ReceiptLine('Obrigado pela preferência!', center: true),
  ];
}

/// Cupom do cashback, à parte do comprovante da venda: o que o cliente ganhou e usou, em destaque,
/// e o saldo para usar ([balanceCents] vazio: sem internet, não mostra). Só sai com ganho ou uso.
List<ReceiptLine> buildCashbackReceipt({
  required String saleCode,
  required DateTime soldAt,
  required String customerName,
  int earnedCents = 0,
  int usedCents = 0,
  int? balanceCents,
  int waitingDays = 0,
  int validityDays = 90,
}) {
  final local = soldAt.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  String day(DateTime value) => '${two(value.day)}/${two(value.month)}/${value.year}';
  String large(String label, int cents) {
    final money = formatCents(cents);
    final space = receiptLargeWidth - money.length;
    return label.padRight(space < label.length + 1 ? label.length + 1 : space) + money;
  }

  final title = 'CASHBACK';
  final left = (receiptLargeWidth - title.length) ~/ 2;
  final release = DateTime(local.year, local.month, local.day + waitingDays);
  final expires = DateTime(release.year, release.month, release.day + validityDays);
  final rule = '-' * receiptBodyWidth;
  return [
    ReceiptLine((' ' * left + title).padRight(receiptLargeWidth), bold: true, large: true, inverse: true),
    ReceiptLine(_twoColumns('Venda $saleCode', day(local))),
    ReceiptLine('Cliente: $customerName'),
    ReceiptLine(rule),
    if (earnedCents > 0) ReceiptLine(large('Ganhou', earnedCents), bold: true, large: true),
    if (usedCents > 0) ReceiptLine(large('Usou', usedCents), bold: true, large: true),
    if (balanceCents != null) ReceiptLine(_twoColumns('Saldo para usar', formatCents(balanceCents))),
    ReceiptLine(rule),
    if (earnedCents > 0)
      ReceiptLine(waitingDays > 0
          ? 'Liberado em ${two(release.day)}/${two(release.month)}. Vale até ${day(expires)}.'
          : 'Vale até ${day(expires)}.'),
    const ReceiptLine('Para usar, peça no caixa na próxima compra.'),
  ];
}

/// Cupom de desconto que o cliente ganhou, à parte do comprovante: o nome em letra branca no fundo
/// preto, o valor, a validade e o código de barras para a próxima compra. Quem tem o papel usa: não
/// leva o nome do cliente.
List<ReceiptLine> buildCouponReceipt({
  required EarnedCoupon coupon,
  required Map<String, dynamic>? fiscal,
  required String saleCode,
  required DateTime soldAt,
}) {
  final local = soldAt.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  final branch = ((fiscal?['branch'] as Map?)?['name'] as String?)?.trim() ?? '';
  // Tarja da largura inteira: o fundo preto passa dos dois lados do nome.
  String band(String text) {
    final fit = text.length > receiptLargeWidth ? text.substring(0, receiptLargeWidth) : text;
    return (' ' * ((receiptLargeWidth - fit.length) ~/ 2) + fit).padRight(receiptLargeWidth);
  }

  final value = coupon.percent
      ? '${(coupon.value / 100).toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '').replaceFirst('.', ',')}%'
      : formatCents(coupon.value);
  final blank = ReceiptLine(band(''), bold: true, large: true, inverse: true);
  return [
    if (branch.isNotEmpty) ReceiptLine(branch, bold: true, center: true, strong: true),
    const ReceiptLine('Você ganhou um cupom de desconto!', center: true),
    blank,
    ReceiptLine(band(coupon.name.toUpperCase()), bold: true, large: true, inverse: true),
    blank,
    ReceiptLine(value, bold: true, center: true, large: true),
    const ReceiptLine('de desconto na próxima compra', center: true),
    ReceiptLine('Válido até ${coupon.expiresOn.split('-').reversed.join('/')}', bold: true, center: true, strong: true),
    ReceiptLine.barcode(coupon.code),
    if (coupon.minTotalCents > 0) ReceiptLine('Em compras a partir de ${formatCents(coupon.minTotalCents)}', center: true),
    if (coupon.departments.isNotEmpty) ...[
      const ReceiptLine('Vale para:', center: true),
      for (final department in coupon.departments) ReceiptLine(receiptName(department, receiptBodyWidth), center: true),
    ],
    const ReceiptLine('Apresente este papel no caixa. Vale uma única vez.', center: true),
    ReceiptLine('Venda $saleCode · ${two(local.day)}/${two(local.month)}/${local.year}', center: true),
  ];
}

String _xmlText(XmlElement? parent, String name) => parent?.findElements(name).firstOrNull?.innerText.trim() ?? '';
int _xmlCents(XmlElement? parent, String name) => ((double.tryParse(_xmlText(parent, name)) ?? 0) * 100).round();

/// Forma de pagamento da NFC-e (tPag) no cupom.
String _paymentLabel(String code, String other) => switch (code) {
  '01' => 'Dinheiro',
  '02' => 'Cheque',
  '03' => 'Cartão de crédito',
  '04' => 'Cartão de débito',
  '05' => 'Crediário',
  '10' => 'Vale-alimentação',
  '11' => 'Vale-refeição',
  '12' => 'Vale-presente',
  '13' => 'Vale-combustível',
  '15' => 'Boleto',
  '16' => 'Depósito',
  '17' => 'PIX',
  '90' => 'Sem pagamento',
  _ => other.isEmpty ? 'Outros' : other,
};

/// Segunda via do cupom da NFC-e montada da nota guardada (o XML autorizado): empresa, itens no
/// mesmo layout do cupom da venda, totais, pagamentos e o bloco fiscal com o QR Code.
List<ReceiptLine> buildNfceReprint(LocalNfce nfce, {required String saleCode}) {
  final document = XmlDocument.parse(nfce.xml);
  final inf = document.findAllElements('infNFe').first;
  final emit = inf.getElement('emit');
  final address = emit?.getElement('enderEmit');
  final total = inf.findAllElements('ICMSTot').firstOrNull;
  final pag = inf.findAllElements('pag').firstOrNull;
  final emitted = nfce.emittedAt.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  final when = '${two(emitted.day)}/${two(emitted.month)}/${emitted.year} ${two(emitted.hour)}:${two(emitted.minute)}';
  final street = [
    _xmlText(address, 'xLgr'),
    _xmlText(address, 'nro'),
    _xmlText(address, 'xBairro'),
    _xmlText(address, 'xMun'),
    _xmlText(address, 'UF'),
  ].where((part) => part.isNotEmpty).join(', ');
  final items = <ReceiptItem>[
    for (final det in inf.findElements('det'))
      if (det.getElement('prod') case final prod?)
        (
          code: _xmlText(prod, 'cProd'),
          name: _xmlText(prod, 'xProd'),
          quantityMilli: ((double.tryParse(_xmlText(prod, 'qCom')) ?? 0) * 1000).round(),
          byWeight: _xmlText(prod, 'uCom').toUpperCase() == 'KG',
          unitPriceCents: _xmlCents(prod, 'vUnCom'),
          discountCents: _xmlCents(prod, 'vDesc'),
          totalCents: _xmlCents(prod, 'vProd') - _xmlCents(prod, 'vDesc'),
        ),
  ];
  final discount = _xmlCents(total, 'vDesc');
  final change = _xmlCents(pag, 'vTroco');
  final name = _xmlText(emit, 'xFant').isEmpty ? _xmlText(emit, 'xNome') : _xmlText(emit, 'xFant');
  return [
    ReceiptLine(name, bold: true, center: true, strong: true),
    ReceiptLine('CNPJ ${_cnpj(_xmlText(emit, 'CNPJ'))}', center: true),
    if (street.isNotEmpty) ReceiptLine(street, center: true),
    ...danfeNfceTitle,
    ReceiptLine(_twoColumns('Venda $saleCode', when)),
    const ReceiptLine('2ª via (reimpressão)', center: true),
    ...receiptItemTable(items),
    ReceiptLine('-' * receiptBodyWidth),
    if (discount > 0) ReceiptLine(_twoColumns('Descontos', '-${formatCents(discount)}')),
    _strongTwoColumns('TOTAL', formatCents(_xmlCents(total, 'vNF'))),
    for (final payment in inf.findAllElements('detPag'))
      ReceiptLine(_twoColumns(_paymentLabel(_xmlText(payment, 'tPag'), _xmlText(payment, 'xPag')), formatCents(_xmlCents(payment, 'vPag')))),
    if (change > 0) _strongTwoColumns('Troco', formatCents(change), bold: false),
    ...nfceReceiptLines(nfce),
    const ReceiptLine('Obrigado pela preferência!', center: true),
  ];
}

/// Nota guardada na central (consulta de vendas de outro caixa ou loja), como a nota do caixa: o QR
/// Code e o endereço da consulta pela chave saem do próprio XML (infNFeSupl). Serve para a 2ª via.
LocalNfce centralNfce(Map<String, dynamic> data) {
  final xml = data['xml'] as String;
  XmlElement? supl;
  try {
    supl = XmlDocument.parse(xml).findAllElements('infNFeSupl').firstOrNull;
  } on XmlException {
    supl = null;
  }
  return LocalNfce(
    id: data['id'] as String,
    saleId: data['sale_id'] as String,
    model: '${data['model'] ?? '65'}',
    series: (data['series'] as num).toInt(),
    number: (data['number'] as num).toInt(),
    accessKey: data['access_key'] as String,
    environment: (data['environment'] as num).toInt(),
    emissionType: (data['emission_type'] as num? ?? 1).toInt(),
    status: data['status'] as String,
    protocol: data['protocol'] as String?,
    statusCode: data['status_code'] as String?,
    reason: data['reason'] as String?,
    xml: xml,
    qrCode: _xmlText(supl, 'qrCode'),
    consultUrl: _xmlText(supl, 'urlChave'),
    emittedAt: DateTime.parse(data['emitted_at'] as String),
    authorizedAt: data['authorized_at'] is String ? DateTime.parse(data['authorized_at'] as String) : null,
  );
}

/// CPF/CNPJ na nota mascarado para o papel: ***.444.777-35 (CNPJ: **.222.333/0001-81).
String maskedInvoiceDocument(String document) {
  final formatted = formatInvoiceDocument(document);
  final dot = formatted.indexOf('.');
  return dot <= 0 ? formatted : '${'*' * dot}${formatted.substring(dot)}';
}

/// Cupom de conferência de uma venda finalizada (dados da central): não é documento fiscal. Traz os
/// códigos de barras para repor a venda numa venda nova, lidos de cima para baixo: o vendedor (V42),
/// o CPF/CNPJ na nota (C + documento, só as barras: o texto sai mascarado) e cada produto com a
/// quantidade (3*código; o código do lote quando é desta loja). A taxa de entrega não entra: ela vem
/// pela entrega.
List<ReceiptLine> buildSaleCheckCoupon(Map<String, dynamic> data, {String? deliveryFeeProductId}) {
  final company = (data['company'] as Map?) ?? const {};
  final branch = (data['branch'] as Map?) ?? const {};
  final terminal = (data['terminal'] as Map?) ?? const {};
  final document = data['document'] as Map?;
  final seller = data['seller'] as Map?;
  final invoiceDocument = data['invoice_document'] as String?;
  final soldAt = DateTime.tryParse('${data['sold_at'] ?? ''}')?.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  final when = soldAt == null ? '' : '${two(soldAt.day)}/${two(soldAt.month)}/${soldAt.year} ${two(soldAt.hour)}:${two(soldAt.minute)}';
  final terminalLabel = terminal['number'] != null ? 'Caixa ${terminal['number']}' : '${terminal['name'] ?? ''}';
  final rule = '-' * receiptBodyWidth;
  final items = [
    for (final item in ((data['items'] as List?) ?? const []).cast<Map>())
      if (item['product_id'] == null || item['product_id'] != deliveryFeeProductId) item,
  ];
  return [
    ReceiptLine('${company['trade_name'] ?? company['legal_name'] ?? ''}', bold: true, center: true, strong: true),
    ReceiptLine('${branch['name'] ?? ''}', center: true),
    const ReceiptLine(''),
    const ReceiptLine('CUPOM DE CONFERÊNCIA', bold: true, center: true, strong: true),
    const ReceiptLine('Não é documento fiscal', center: true),
    const ReceiptLine(''),
    ReceiptLine(_twoColumns('Venda ${data['sale_code'] ?? ''}', when)),
    ReceiptLine(_twoColumns(
      terminalLabel,
      document == null ? 'Sem nota' : '${document['model'] == '55' ? 'NF-e' : 'NFC-e'} ${document['number']} Série ${document['series']}',
    )),
    ReceiptLine(rule),
    if (seller != null && seller['code'] != null) ...[
      for (final text in _wrap('Vendedor: ${seller['code']} - ${seller['name'] ?? ''}')) ReceiptLine(text),
      ReceiptLine.barcode(sellerScanText((seller['code'] as num).toInt())),
    ],
    if (invoiceDocument != null && invoiceDocument.isNotEmpty) ...[
      ReceiptLine('CPF na nota: ${maskedInvoiceDocument(invoiceDocument)}'.replaceFirst('CPF', invoiceDocument.length == 14 ? 'CNPJ' : 'CPF')),
      ReceiptLine.barcode(invoiceDocumentScanText(invoiceDocument), barcodeText: false),
    ],
    ReceiptLine(rule),
    for (final item in items) ...[
      for (final text in _wrap('${item['line'] ?? ''} ${item['product_name'] ?? ''}')) ReceiptLine(text),
      ReceiptLine([
        '  Qtd. ${formatMilli(((item['quantity'] as num) * 1000).round())}',
        if (item['batch_number'] != null) 'Lote ${item['batch_number']}',
      ].join(' · ')),
      ReceiptLine.barcode(itemScanText(((item['quantity'] as num) * 1000).round(), '${item['scan_code']}')),
    ],
    if (items.isEmpty) const ReceiptLine('Sem produtos.', center: true),
    ReceiptLine(rule),
    // Linha maior que a bobina sai inteira na letra menor.
    const ReceiptLine('Passe os códigos na nova venda, de cima para baixo.', center: true),
  ];
}

/// Parte fiscal do DANFE NFC-e: número, série, protocolo, consulta pela chave e o QR Code.
/// NF-e de venda (modelo 55): o documento fiscal é o DANFE A4; o cupom só diz qual é a nota.
List<ReceiptLine> nfeReceiptLines(LocalNfce nfe) {
  final key = nfe.accessKey.replaceAllMapped(RegExp(r'(\d{4})(?=\d)'), (match) => '${match[1]} ');
  return [
    ReceiptLine('NF-e nº ${nfe.number} Série ${nfe.series}', bold: true, center: true, strong: true),
    ReceiptLine(key, center: true),
    if (nfe.environment == 2) const ReceiptLine('EMITIDA EM HOMOLOGAÇÃO - SEM VALOR FISCAL', center: true),
    ReceiptLine(
      nfe.authorized ? 'Documento fiscal: DANFE em folha A4.' : 'NF-e enviada à Sefaz; aguardando a autorização.',
      center: true,
    ),
  ];
}

/// Consumidor como está na nota (o que vale é o XML): CPF ou CNPJ formatado, ou não identificado.
String consumerLine(String xml) {
  XmlElement? dest;
  try {
    dest = XmlDocument.parse(xml).findAllElements('dest').firstOrNull;
  } on XmlException {
    dest = null;
  }
  final cpf = dest?.getElement('CPF')?.innerText ?? '';
  final cnpj = dest?.getElement('CNPJ')?.innerText ?? '';
  if (cpf.length == 11) return 'CONSUMIDOR CPF: ${formatInvoiceDocument(cpf)}';
  if (cnpj.length == 14) return 'CONSUMIDOR CNPJ: ${formatInvoiceDocument(cnpj)}';
  return 'CONSUMIDOR NÃO IDENTIFICADO';
}

/// CPF 529.982.247-25 ou CNPJ 12.345.678/0001-95 (o CNPJ pode ter letras).
String formatInvoiceDocument(String document) => document.length == 11
    ? '${document.substring(0, 3)}.${document.substring(3, 6)}.${document.substring(6, 9)}-${document.substring(9)}'
    : document.length == 14
    ? '${document.substring(0, 2)}.${document.substring(2, 5)}.${document.substring(5, 8)}/${document.substring(8, 12)}-${document.substring(12)}'
    : document;

List<ReceiptLine> nfceReceiptLines(LocalNfce nfce) {
  String two(int value) => value.toString().padLeft(2, '0');
  String moment(DateTime value) {
    final local = value.toLocal();
    return '${two(local.day)}/${two(local.month)}/${local.year} ${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
  }

  // Chave em grupos de quatro, em duas linhas (seis grupos e cinco), como no modelo.
  final groups = RegExp(r'\d{1,4}').allMatches(nfce.accessKey).map((match) => match[0]!).toList();
  final keyLines = groups.length <= 6 ? [groups.join(' ')] : [groups.take(6).join(' '), groups.skip(6).join(' ')];
  // QR Code à esquerda e os dados da nota à direita; cada linha do lado diminui a letra até caber.
  return [
    ReceiptLine.qrBlock(nfce.qrCode, [
      if (nfce.status == 'contingency') ...[
        const ReceiptLine('EMITIDA EM CONTINGÊNCIA', bold: true, center: true),
        const ReceiptLine('Pendente de autorização', center: true),
      ],
      if (nfce.environment == 2) ...[
        const ReceiptLine('EMITIDA EM AMBIENTE DE HOMOLOGAÇÃO', bold: true, center: true),
        const ReceiptLine('SEM VALOR FISCAL', bold: true, center: true),
      ],
      if (nfce.simulated) const ReceiptLine('NOTA SIMULADA, NÃO ENVIADA À SEFAZ', bold: true, center: true),
      ReceiptLine(consumerLine(nfce.xml), center: true),
      ReceiptLine('NFC-e nº ${nfce.number} Série ${nfce.series} ${moment(nfce.emittedAt)}', center: true),
      if (nfce.protocol != null && nfce.authorizedAt != null) ...[
        const ReceiptLine('Protocolo de autorização:', center: true),
        ReceiptLine('${nfce.protocol} ${moment(nfce.authorizedAt!)}', center: true),
      ],
      const ReceiptLine('Consulte pela chave de acesso em', center: true),
      ReceiptLine(nfce.consultUrl, center: true),
      for (final line in keyLines) ReceiptLine(line, center: true),
    ]),
  ];
}

/// Cupom do orçamento: o caixa lê o código de barras. Os códigos dos produtos ficam à vista para
/// passar um a um se o caixa estiver sem internet.
List<ReceiptLine> buildQuoteReceipt({
  required Map<String, dynamic>? fiscal,
  required String quoteCode,
  required DateTime quotedAt,
  required DateTime validUntil,
  required Cart cart,
  int? cardNumber,
}) {
  final branch = (fiscal?['branch'] as Map?) ?? const {};
  final company = (fiscal?['company'] as Map?) ?? const {};
  String two(int value) => value.toString().padLeft(2, '0');
  String day(DateTime value) => '${two(value.day)}/${two(value.month)}/${value.year}';
  final local = quotedAt.toLocal();
  return [
    ReceiptLine((company['trade_name'] ?? company['legal_name'] ?? '') as String, bold: true, center: true, strong: true),
    ReceiptLine('${branch['name'] ?? ''}', center: true),
    const ReceiptLine(''),
    const ReceiptLine('ORÇAMENTO', bold: true, center: true, strong: true),
    const ReceiptLine('NÃO É DOCUMENTO FISCAL', center: true),
    const ReceiptLine(''),
    ReceiptLine(_twoColumns('Orçamento $quoteCode', '${day(local)} ${two(local.hour)}:${two(local.minute)}')),
    if (cardNumber != null) ReceiptLine('Plaquinha $cardNumber', bold: true),
    if (cart.seller != null) ReceiptLine('Vendedor: ${cart.seller!.name}'),
    if (cart.customer != null) for (final text in _wrap('Cliente: ${cart.customer!.name}')) ReceiptLine(text),
    ReceiptLine('-' * receiptBodyWidth),
    for (var index = 0; index < cart.lines.length; index += 1) ...[
      for (final text in _wrap('${index + 1} ${cart.lines[index].product.code} ${cart.lines[index].product.name}')) ReceiptLine(text),
      ReceiptLine(_twoColumns(
        '  ${cart.lines[index].quantityText} x ${formatCents(cart.lines[index].unitPriceCents)}',
        formatCents(cart.lines[index].totalCents),
      )),
      if (cart.lines[index].discountCents > 0)
        ReceiptLine(_twoColumns('  desconto', '-${formatCents(cart.lines[index].discountCents)}')),
    ],
    ReceiptLine('-' * receiptBodyWidth),
    _strongTwoColumns('TOTAL', formatCents(cart.totalCents)),
    const ReceiptLine(''),
    ReceiptLine('Válido até ${day(validUntil)}', center: true),
    const ReceiptLine('O preço é conferido no caixa na hora da compra.', center: true),
    ReceiptLine.barcode(quoteCode),
  ];
}

/// Destino do valor devolvido, como sai no comprovante e na tela.
const returnDestinationLabels = {
  'credit': 'Crédito para nova compra',
  'agreement': 'Abatimento na fatura do convênio',
  'cash': 'Dinheiro ao cliente',
  'store_credit': 'Abatimento no crediário',
};

/// Comprovante da devolução: o documento (com código de barras) que a sangria pede quando o valor
/// volta em dinheiro, ou que vale como crédito para nova compra.
List<ReceiptLine> buildReturnReceipt({
  required Map<String, dynamic>? fiscal,
  required String code,
  required String saleCode,
  required List<({String name, int quantityMilli, bool byWeight, int amountCents})> items,
  required int totalCents,
  required String destination,
  required String reason,
  int cashbackRefundCents = 0,
  required String operatorName,
  String? authorizerName,
  required DateTime at,
  required int terminalNumber,
}) => [
  ..._cashHeader(fiscal, 'DEVOLUÇÃO', at, terminalNumber),
  ReceiptLine(_twoColumns('Documento $code', 'Venda $saleCode'), bold: true),
  for (final item in items) ...[
    for (final text in _wrap(item.name)) ReceiptLine(text),
    ReceiptLine(_twoColumns(item.byWeight ? '  ${formatWeight(item.quantityMilli)}' : '  ${formatMilli(item.quantityMilli)} un', formatCents(item.amountCents))),
  ],
  ReceiptLine('-' * receiptBodyWidth),
  _strongTwoColumns('TOTAL DEVOLVIDO', formatCents(totalCents)),
  if (cashbackRefundCents > 0) ...[
    ReceiptLine(_twoColumns('Volta como cashback', formatCents(cashbackRefundCents))),
    _strongTwoColumns('Para o destino', formatCents(totalCents - cashbackRefundCents)),
  ],
  ReceiptLine('Destino: ${returnDestinationLabels[destination] ?? destination}'),
  for (final text in _wrap(switch (destination) {
    'cash' => 'O valor sai do caixa por uma sangria de devolução com este documento.',
    'credit' => 'Apresente este documento na próxima compra nesta loja.',
    'store_credit' => 'O valor abate o que o cliente deve no crediário.',
    _ => 'O valor é abatido na próxima fatura do convênio.',
  })) ReceiptLine(text),
  for (final text in _wrap('Motivo: $reason')) ReceiptLine(text),
  ReceiptLine('Operador: $operatorName'),
  if (authorizerName != null) ReceiptLine('Liberada por: $authorizerName'),
  ReceiptLine.barcode(code),
  const ReceiptLine(''),
  const ReceiptLine('______________________________', center: true),
  const ReceiptLine('Cliente', center: true),
];

/// Cabeçalho comum dos comprovantes de caixa.
List<ReceiptLine> _cashHeader(Map<String, dynamic>? fiscal, String title, DateTime at, int terminalNumber) {
  final branch = (fiscal?['branch'] as Map?) ?? const {};
  final company = (fiscal?['company'] as Map?) ?? const {};
  final local = at.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return [
    ReceiptLine((company['trade_name'] ?? company['legal_name'] ?? '') as String, bold: true, center: true, strong: true),
    ReceiptLine('${branch['name'] ?? ''} · Caixa $terminalNumber', center: true),
    const ReceiptLine(''),
    ReceiptLine(title, bold: true, center: true, strong: true),
    ReceiptLine('${two(local.day)}/${two(local.month)}/${local.year} ${two(local.hour)}:${two(local.minute)}', center: true),
    ReceiptLine('-' * receiptBodyWidth),
  ];
}

/// Comprovante de sangria ou suprimento, para ir junto com o envelope (com as assinaturas).
List<ReceiptLine> buildCashMovementReceipt({
  required Map<String, dynamic>? fiscal,
  required bool withdrawal,
  required int amountCents,
  required String reason,
  required String operatorName,
  String? releaserName,
  required DateTime at,
  required int terminalNumber,
}) => [
  ..._cashHeader(fiscal, withdrawal ? 'SANGRIA' : 'SUPRIMENTO', at, terminalNumber),
  _strongTwoColumns('Valor', formatCents(amountCents)),
  for (final text in _wrap('Motivo: $reason')) ReceiptLine(text),
  ReceiptLine('Operador: $operatorName'),
  if (releaserName != null) ReceiptLine('Liberada por: $releaserName'),
  const ReceiptLine(''),
  const ReceiptLine(''),
  const ReceiptLine('______________________________', center: true),
  const ReceiptLine('Operador', center: true),
  const ReceiptLine(''),
  const ReceiptLine('______________________________', center: true),
  ReceiptLine(withdrawal ? 'Quem recebeu o dinheiro' : 'Quem entregou o dinheiro', center: true),
];

/// Comprovante do fechamento: só o que o operador contou. O esperado e a diferença ficam na retaguarda.
List<ReceiptLine> buildClosingReceipt({
  required Map<String, dynamic>? fiscal,
  required Map<String, int> countedCents,
  required Map<String, String> labels,
  required String operatorName,
  required DateTime openedAt,
  required DateTime at,
  required int terminalNumber,
  String? note,
}) {
  final local = openedAt.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return [
    ..._cashHeader(fiscal, 'FECHAMENTO DE CAIXA', at, terminalNumber),
    ReceiptLine('Aberto em ${two(local.day)}/${two(local.month)} ${two(local.hour)}:${two(local.minute)}'),
    ReceiptLine('Operador: $operatorName'),
    ReceiptLine('-' * receiptBodyWidth),
    const ReceiptLine('Valores contados', bold: true),
    for (final entry in countedCents.entries) ReceiptLine(_twoColumns(labels[entry.key] ?? entry.key, formatCents(entry.value))),
    if (note != null && note.trim().isNotEmpty) ...[
      const ReceiptLine(''),
      for (final text in _wrap('Observação: ${note.trim()}')) ReceiptLine(text),
    ],
    const ReceiptLine(''),
    const ReceiptLine('A conferência é feita pela gerência.', center: true),
    const ReceiptLine(''),
    const ReceiptLine('______________________________', center: true),
    const ReceiptLine('Operador', center: true),
  ];
}

/// Cupom do Pix por QR Code (não é documento fiscal): a loja, "Pague com Pix", o valor, o QR Code
/// grande para o celular ler, o "Pix copia e cola" e o recebedor, como na tela do pagamento. O copia
/// e cola é a única linha que quebra: é um código longo, cortado em pedaços na largura da fonte B
/// (juntos, dão o código inteiro, sem tirar nem pôr letra).
List<ReceiptLine> buildPixQrCoupon({required Map<String, dynamic>? fiscal, required String code, required int cents, required String receiver}) {
  final company = (fiscal?['company'] as Map?) ?? const {};
  final branch = (fiscal?['branch'] as Map?) ?? const {};
  final store = '${company['trade_name'] ?? company['legal_name'] ?? ''}';
  return [
    if (store.isNotEmpty) ReceiptLine(store, bold: true, center: true, strong: true),
    if ('${branch['name'] ?? ''}'.isNotEmpty) ReceiptLine('${branch['name']}', center: true),
    const ReceiptLine(''),
    const ReceiptLine('PAGUE COM PIX', bold: true, center: true, strong: true),
    const ReceiptLine('Não é documento fiscal', center: true),
    const ReceiptLine(''),
    ReceiptLine(formatCents(cents), bold: true, center: true, large: true),
    const ReceiptLine(''),
    ReceiptLine.qr(code),
    const ReceiptLine(''),
    const ReceiptLine('Ou use o Pix copia e cola:', center: true),
    for (var start = 0; start < code.length; start += receiptBodyWidth)
      ReceiptLine(code.substring(start, start + receiptBodyWidth < code.length ? start + receiptBodyWidth : code.length)),
    const ReceiptLine(''),
    ReceiptLine('Recebedor: $receiver', center: true),
  ];
}

/// Para onde vai o comprovante.
abstract class ReceiptPrinter {
  /// Descrição curta para a tela (nome da impressora ou a pasta do PDF).
  String get description;

  Future<void> print(String saleCode, List<ReceiptLine> lines);
}

/// Impressora que devolve o trabalho mandado, para o caixa acompanhar se ele saiu da fila (a térmica
/// deste computador e a do Suri Impressão). O PDF não tem fila.
abstract interface class QueuedReceiptPrinter implements ReceiptPrinter {
  /// Como o [print], e volta assim que a fila aceita. Null: não dá para acompanhar.
  Future<QueueJob?> printQueued(String saleCode, List<ReceiptLine> lines);
}

// Página de código 860 (português) das impressoras térmicas: acentos que a bobina sabe desenhar.
const _cp860 = {
  'Ç': 0x80, 'ü': 0x81, 'é': 0x82, 'â': 0x83, 'ã': 0x84, 'à': 0x85, 'Á': 0x86, 'ç': 0x87, 'ê': 0x88, 'Ê': 0x89,
  'è': 0x8A, 'Í': 0x8B, 'Ô': 0x8C, 'ì': 0x8D, 'Ã': 0x8E, 'Â': 0x8F, 'É': 0x90, 'À': 0x91, 'È': 0x92, 'ô': 0x93,
  'õ': 0x94, 'ò': 0x95, 'Ú': 0x96, 'ù': 0x97, 'Ì': 0x98, 'Õ': 0x99, 'Ü': 0x9A, 'Ù': 0x9D, 'Ó': 0x9F, 'á': 0xA0,
  'í': 0xA1, 'ó': 0xA2, 'ú': 0xA3, 'ñ': 0xA4, 'Ñ': 0xA5, 'ª': 0xA6, 'º': 0xA7, 'Ò': 0xA9, '·': 0xFA,
};

/// Imagem de 1 bit para a térmica: [bits] com as linhas em sequência, [width] / 8 bytes cada,
/// bit 1 = ponto preto.
class MonoImage {
  const MonoImage({required this.width, required this.height, required this.bits});

  final int width;
  final int height;
  final Uint8List bits;
}

/// Comandos ESC/POS: inicia, escolhe a página 860, escreve as linhas e corta o papel. O corpo sai
/// na fonte menor (fonte B); o destaque, na normal (fonte A), ou na B, inteiro, se não couber. O
/// bloco do QR com texto ao lado sai como imagem quando [images] traz a imagem dele (pelo índice da
/// linha); sem a imagem, sai o texto centralizado e o QR embaixo.
Uint8List encodeEscPos(List<ReceiptLine> lines, {Map<int, MonoImage> images = const {}}) {
  final bytes = BytesBuilder();
  bytes.add([0x1B, 0x40]); // ESC @: reinicia
  bytes.add([0x1B, 0x74, 0x03]); // ESC t 3: página 860
  void text(ReceiptLine line) {
    bytes.add([0x1B, 0x61, line.center ? 1 : 0]); // ESC a: alinhamento
    bytes.add([0x1B, 0x45, line.bold ? 1 : 0]); // ESC E: negrito
    bytes.add([0x1B, 0x4D, line.small ? 1 : 0]); // ESC M: fonte A (46 ou 40 colunas úteis) ou B (60 ou 52)
    bytes.add([0x1D, 0x21, line.large ? 0x11 : 0x00]); // GS !: dobro da largura e da altura
    // Borda da esquerda: espaços na fonte da linha, sempre em branco (a letra invertida vem depois).
    bytes.add([0x1D, 0x42, 0]);
    if (!line.center) bytes.add(List.filled(line.small ? receiptSmallMarginColumns : receiptMarginColumns, 0x20));
    if (line.inverse) bytes.add([0x1D, 0x42, 1]); // GS B: letra branca no fundo preto
    final max = line.large ? receiptLargeWidth : receiptSmallWidth;
    final content = line.text.length > max ? line.text.substring(0, max) : line.text;
    for (final char in content.split('')) {
      final code = char.codeUnitAt(0);
      bytes.addByte(code < 0x80 ? code : (_cp860[char] ?? 0x3F));
    }
    bytes.addByte(0x0A);
  }

  for (final (index, line) in lines.indexed) {
    if (line.qr && images[index] != null) {
      final image = images[index]!;
      final rowBytes = image.width ~/ 8;
      bytes.add([0x1B, 0x61, 1]);
      // GS v 0: imagem de bits, largura em bytes e altura em pontos.
      bytes.add([0x1D, 0x76, 0x30, 0x00, rowBytes & 0xFF, rowBytes >> 8, image.height & 0xFF, image.height >> 8]);
      bytes.add(image.bits);
      bytes.addByte(0x0A);
      continue;
    }
    if (line.qr) {
      for (final item in line.side) {
        text(item);
      }
      final data = line.text.codeUnits.where((code) => code < 0x80).toList();
      final size = data.length + 3;
      bytes.add([0x1B, 0x61, 1]);
      bytes.add([0x1D, 0x28, 0x6B, 4, 0, 0x31, 0x41, 0x32, 0x00]); // modelo 2
      bytes.add([0x1D, 0x28, 0x6B, 3, 0, 0x31, 0x43, 4]); // módulo 4: uns 25 a 30 mm, o mínimo do DANFE NFC-e
      bytes.add([0x1D, 0x28, 0x6B, 3, 0, 0x31, 0x45, 0x31]); // correção M
      bytes.add([0x1D, 0x28, 0x6B, size & 0xFF, size >> 8, 0x31, 0x50, 0x30, ...data]); // guarda o conteúdo
      bytes.add([0x1D, 0x28, 0x6B, 3, 0, 0x31, 0x51, 0x30]); // imprime
      bytes.addByte(0x0A);
      continue;
    }
    if (line.barcode) {
      final data = line.text.codeUnits.where((code) => code < 0x80).toList();
      bytes.add([0x1B, 0x61, 1]); // centraliza
      bytes.add([0x1D, 0x68, 80]); // GS h: altura
      bytes.add([0x1D, 0x77, 2]); // GS w: largura do módulo
      bytes.add([0x1D, 0x48, line.barcodeText ? 2 : 0]); // GS H: texto embaixo (ou nenhum)
      bytes.add([0x1D, 0x6B, 73, data.length + 2, 0x7B, 0x42, ...data]); // GS k Code 128, conjunto B
      bytes.addByte(0x0A);
      continue;
    }
    text(line);
  }
  bytes.add([0x1B, 0x64, 0x04]); // avança 4 linhas
  bytes.add([0x1D, 0x56, 0x42, 0x00]); // GS V B 0: corte parcial
  return bytes.toBytes();
}

/// Tamanho da letra do PDF: um ponto menor que o de antes (7 pt).
const _pdfFontSize = 6.0;

/// Borda branca do PDF dos dois lados da bobina.
const _pdfMargin = 6 * PdfPageFormat.mm;

/// Salva o comprovante em PDF, para testar sem impressora ou guardar a segunda via.
class PdfReceiptPrinter implements ReceiptPrinter {
  PdfReceiptPrinter(this.directory);

  final Directory directory;

  @override
  String get description => 'PDF em ${directory.path}';

  /// Último arquivo gerado, para a tela oferecer "Abrir".
  File? lastFile;

  @override
  Future<void> print(String saleCode, List<ReceiptLine> lines) async {
    final document = pw.Document(title: 'Venda $saleCode');
    final font = pw.Font.courier();
    final bold = pw.Font.courierBold();
    document.addPage(pw.Page(
      // Bobina de 80 mm com a altura do conteúdo (sem sobra) e a borda dos dois lados. Courier tem
      // 0,6 do tamanho da fonte por caractere: o corpo (60 ou 52 colunas) fica em até 6 pt, o que
      // cabe nos 192,8 pt úteis, e o destaque na proporção da térmica (ver [_pdfSizes]).
      pageFormat: const PdfPageFormat(80 * PdfPageFormat.mm, double.infinity,
          marginTop: 3 * PdfPageFormat.mm, marginBottom: 3 * PdfPageFormat.mm, marginLeft: _pdfMargin, marginRight: _pdfMargin),
      build: (context) => pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
        children: [
          for (final line in lines)
            if (line.qr && line.side.isNotEmpty)
              // QR à esquerda e os dados da nota à direita, cada linha encolhendo até caber.
              pw.Padding(
                padding: const pw.EdgeInsets.symmetric(vertical: 1 * PdfPageFormat.mm),
                child: pw.Row(
                  crossAxisAlignment: pw.CrossAxisAlignment.center,
                  children: [
                    pw.BarcodeWidget(barcode: pw.Barcode.qrCode(), data: line.text, width: 25 * PdfPageFormat.mm, height: 25 * PdfPageFormat.mm),
                    pw.SizedBox(width: 2 * PdfPageFormat.mm),
                    pw.Expanded(
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
                        children: [for (final item in line.side) _pdfLine(item, font, bold, width: _pdfSideWidth)],
                      ),
                    ),
                  ],
                ),
              )
            else if (line.qr)
              pw.Center(
                child: pw.Padding(
                  padding: const pw.EdgeInsets.symmetric(vertical: 1 * PdfPageFormat.mm),
                  child: pw.BarcodeWidget(barcode: pw.Barcode.qrCode(), data: line.text, width: 25 * PdfPageFormat.mm, height: 25 * PdfPageFormat.mm),
                ),
              )
            else if (line.barcode)
              pw.Padding(
                padding: const pw.EdgeInsets.symmetric(vertical: 2 * PdfPageFormat.mm, horizontal: 8 * PdfPageFormat.mm),
                child: pw.BarcodeWidget(
                  barcode: pw.Barcode.code128(),
                  data: line.text,
                  drawText: line.barcodeText,
                  height: 12 * PdfPageFormat.mm,
                  textStyle: pw.TextStyle(font: font, fontSize: _pdfFontSize),
                ),
              )
            else
              _pdfLine(line, font, bold),
        ],
      ),
    ));
    directory.createSync(recursive: true);
    final file = File('${directory.path}${Platform.pathSeparator}venda-$saleCode.pdf');
    await file.writeAsBytes(await document.save(), flush: true);
    lastFile = file;
  }
}

/// Largura útil da bobina no PDF (80 mm menos as margens) e a da coluna ao lado do QR Code.
const _pdfWidth = 80 * PdfPageFormat.mm - 2 * _pdfMargin;
const _pdfSideWidth = _pdfWidth - 27 * PdfPageFormat.mm;

/// Letra do PDF como na térmica: o corpo no tamanho em que as colunas da fonte B cabem (no máximo
/// 6 pt) e o destaque (fonte A) 4/3 dele, até as colunas da fonte A ocuparem a mesma largura.
({double body, double strong}) _pdfSizes() {
  double fit(int columns) => _pdfWidth / (columns * 0.6);
  final body = fit(receiptBodyWidth) < _pdfFontSize ? fit(receiptBodyWidth) : _pdfFontSize;
  final strong = fit(receiptWidth) < body * 4 / 3 ? fit(receiptWidth) : body * 4 / 3;
  return (body: body, strong: strong);
}

/// Linha de texto do PDF: nunca quebra; a que não cabe diminui a letra até caber na largura
/// (Courier tem 0,6 do tamanho da letra por caractere).
pw.Widget _pdfLine(ReceiptLine line, pw.Font font, pw.Font bold, {double width = _pdfWidth}) {
  final sizes = _pdfSizes();
  final size = line.large ? _pdfFontSize * 2 : line.small ? sizes.body : sizes.strong;
  final fits = line.text.isEmpty ? size : width / (line.text.length * 0.6);
  final text = pw.Text(
    line.text.isEmpty ? ' ' : line.text,
    softWrap: false,
    maxLines: 1,
    textAlign: line.center ? pw.TextAlign.center : pw.TextAlign.left,
    style: pw.TextStyle(
      font: line.bold ? bold : font,
      fontSize: fits < size ? fits : size,
      lineSpacing: 0,
      color: line.inverse ? PdfColors.white : PdfColors.black,
    ),
  );
  return line.inverse ? pw.Container(color: PdfColors.black, child: text) : text;
}


String _brDay(String day) => day.split('-').reversed.join('/');

/// Comprovante do recebimento do crediário: valor, quanto foi para multa e juros e o que ficou em
/// aberto (conta deste terminal; a central confirma na próxima sincronização).
List<ReceiptLine> buildCreditPaymentReceipt({
  required Map<String, dynamic>? fiscal,
  required String customerName,
  required int customerCode,
  required CreditReceiptPlan plan,
  required List<({String label, int amountCents})> payments,
  int changeCents = 0,
  required int remainingCents,
  required List<({String dueDate, int openCents})> nextDue,
  List<String> releasedBy = const [],
  required String operatorName,
  required DateTime at,
  required int terminalNumber,
}) => [
  ..._cashHeader(fiscal, 'RECEBIMENTO DO CREDIÁRIO', at, terminalNumber),
  for (final line in _wrap('Cliente: $customerCode $customerName')) ReceiptLine(line),
  ReceiptLine(_twoColumns('Total das parcelas marcadas', formatCents(plan.totalCents))),
  if (plan.waivedFeeCents > 0) ReceiptLine(_twoColumns('Multa retirada', '-${formatCents(plan.waivedFeeCents)}')),
  if (plan.waivedInterestCents > 0) ReceiptLine(_twoColumns('Juros retirados', '-${formatCents(plan.waivedInterestCents)}')),
  if (plan.discountCents > 0) ReceiptLine(_twoColumns('Desconto', '-${formatCents(plan.discountCents)}')),
  if (plan.roundingCents > 0) ReceiptLine(_twoColumns('Arredondamento', '-${formatCents(plan.roundingCents)}')),
  if (plan.dueCents != plan.totalCents) ReceiptLine(_twoColumns('Total a pagar', formatCents(plan.dueCents))),
  _strongTwoColumns('Valor recebido', formatCents(plan.appliedCents)),
  for (final payment in payments) ReceiptLine(_twoColumns('  ${payment.label}', formatCents(payment.amountCents))),
  if (changeCents > 0) _strongTwoColumns('Troco', formatCents(changeCents), bold: false),
  if (_paidCharges(plan) > 0) ReceiptLine(_twoColumns('Multa e juros pagos', formatCents(_paidCharges(plan)))),
  ReceiptLine(_twoColumns('Pago nas parcelas', formatCents(plan.appliedCents - _paidCharges(plan)))),
  ReceiptLine(_twoColumns('Fica em aberto', formatCents(remainingCents))),
  for (final text in {
    for (final item in plan.installments)
      if (item.newDueDate != null) '  Vencimento ${_brDay(item.dueDate)} passa para ${_brDay(item.newDueDate!)}',
  })
    ReceiptLine(text),
  for (final due in nextDue) ReceiptLine(_twoColumns('  Vence ${_brDay(due.dueDate)}', formatCents(due.openCents))),
  ReceiptLine('Operador: $operatorName'),
  if (releasedBy.isNotEmpty)
    for (final line in _wrap('Liberado por: ${releasedBy.join(', ')}')) ReceiptLine(line),
  const ReceiptLine(''),
  const ReceiptLine('Guarde este comprovante.', center: true),
];

int _paidCharges(CreditReceiptPlan plan) =>
    plan.installments.fold(0, (sum, item) => sum + item.payment.feeCents + item.payment.interestCents);
