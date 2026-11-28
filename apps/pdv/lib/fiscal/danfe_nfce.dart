import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:xml/xml.dart';

/// DANFE da NFC-e (modelo 65) em PDF, na largura da bobina de 80 mm, montado a partir do XML da nota
/// com o protocolo (nfeProc). É o que vai por e-mail ao cliente; no caixa o cupom sai na impressora
/// térmica. Traz o emitente, os itens, os totais, os pagamentos, a consulta pela chave, o consumidor,
/// o protocolo e o QR Code. Em homologação avisa que não tem valor fiscal.
Future<Uint8List> buildDanfeNfce(String xml) async {
  final doc = XmlDocument.parse(xml);
  final inf = doc.findAllElements('infNFe').first;
  final ide = inf.getElement('ide')!;
  final emit = inf.getElement('emit')!;
  final dest = inf.getElement('dest');
  final total = inf.findAllElements('ICMSTot').first;
  final protocol = doc.findAllElements('infProt').firstOrNull;
  final supl = doc.findAllElements('infNFeSupl').firstOrNull;
  final key = (inf.getAttribute('Id') ?? '').replaceFirst('NFe', '');
  final homologation = _t(ide, 'tpAmb') == '2';
  final contingency = _t(ide, 'tpEmis') == '9';

  final regular = pw.Font.helvetica();
  final bold = pw.Font.helveticaBold();
  final text = pw.TextStyle(font: regular, fontSize: 7);
  final small = pw.TextStyle(font: regular, fontSize: 6);
  final strong = pw.TextStyle(font: bold, fontSize: 7);
  final title = pw.TextStyle(font: bold, fontSize: 8);

  pw.Widget center(String value, {pw.TextStyle? style}) =>
      pw.Text(_safe(value), style: style ?? text, textAlign: pw.TextAlign.center);
  pw.Widget pair(String label, String value, {pw.TextStyle? style}) => pw.Row(
    children: [
      pw.Expanded(child: pw.Text(_safe(label), style: style ?? text)),
      pw.Text(_safe(value), style: style ?? text),
    ],
  );
  pw.Widget rule() => pw.Padding(
    padding: const pw.EdgeInsets.symmetric(vertical: 3),
    child: pw.Divider(thickness: 0.4, height: 1),
  );

  final address = emit.getElement('enderEmit')!;
  final items = inf.findElements('det').toList();
  final payments = inf.findAllElements('detPag').toList();
  final change = _t(inf.findAllElements('pag').firstOrNull, 'vTroco');
  final discount = _t(total, 'vDesc');
  final taxes = _t(total, 'vTotTrib');
  final products = _t(total, 'vProd');
  final finalValue = _t(total, 'vNF');
  final other = _sum(_sum(_t(total, 'vOutro'), _t(total, 'vFrete')), _t(total, 'vSeg'));

  final consumer = dest == null
      ? 'CONSUMIDOR NÃO IDENTIFICADO'
      : _t(dest, 'CNPJ').isNotEmpty
          ? 'CONSUMIDOR CNPJ ${_cnpj(_t(dest, 'CNPJ'))}'
          : _t(dest, 'CPF').isNotEmpty
              ? 'CONSUMIDOR CPF ${_maskedCpf(_t(dest, 'CPF'))}'
              : 'CONSUMIDOR ${_t(dest, 'xNome')}';

  final content = <pw.Widget>[
    center(_t(emit, 'xFant').isEmpty ? _t(emit, 'xNome') : _t(emit, 'xFant'), style: title),
    center(_t(emit, 'xNome'), style: small),
    center('CNPJ ${_cnpj(_t(emit, 'CNPJ'))}  IE ${_t(emit, 'IE')}', style: small),
    center('${_t(address, 'xLgr')}, ${_t(address, 'nro')} - ${_t(address, 'xBairro')}', style: small),
    center('${_t(address, 'xMun')} - ${_t(address, 'UF')}', style: small),
    rule(),
    center('DANFE NFC-e - Documento Auxiliar da Nota Fiscal de Consumidor Eletrônica', style: strong),
    if (homologation) ...[
      pw.SizedBox(height: 2),
      center('EMITIDA EM AMBIENTE DE HOMOLOGAÇÃO - SEM VALOR FISCAL', style: strong),
    ],
    if (contingency) center('EMITIDA EM CONTINGÊNCIA', style: strong),
    rule(),
    pw.Row(children: [
      pw.Expanded(flex: 6, child: pw.Text('Código / Descrição', style: strong)),
      pw.Expanded(flex: 2, child: pw.Text('Qtde', style: strong, textAlign: pw.TextAlign.right)),
      pw.Expanded(flex: 3, child: pw.Text('Unit.', style: strong, textAlign: pw.TextAlign.right)),
      pw.Expanded(flex: 3, child: pw.Text('Total', style: strong, textAlign: pw.TextAlign.right)),
    ]),
    for (final det in items) ...[
      pw.Text(_safe('${_t(det.getElement('prod'), 'cProd')} ${_t(det.getElement('prod'), 'xProd')}'), style: text),
      pw.Row(children: [
        pw.Expanded(flex: 6, child: pw.Text(_t(det.getElement('prod'), 'uCom'), style: small)),
        pw.Expanded(flex: 2, child: pw.Text(_quantity(_t(det.getElement('prod'), 'qCom')), style: text, textAlign: pw.TextAlign.right)),
        pw.Expanded(flex: 3, child: pw.Text(_money(_t(det.getElement('prod'), 'vUnCom')), style: text, textAlign: pw.TextAlign.right)),
        pw.Expanded(flex: 3, child: pw.Text(_money(_t(det.getElement('prod'), 'vProd')), style: text, textAlign: pw.TextAlign.right)),
      ]),
    ],
    rule(),
    pair('Qtde. total de itens', '${items.length}'),
    pair('Valor total R\$', _money(products)),
    if (_positive(discount)) pair('Descontos R\$', _money(discount)),
    if (_positive(other)) pair('Acréscimos R\$', _money(other)),
    pair('Valor a pagar R\$', _money(finalValue), style: strong),
    pw.SizedBox(height: 2),
    pair('Forma de pagamento', 'Valor pago R\$', style: strong),
    for (final payment in payments) pair(_paymentName(_t(payment, 'tPag')), _money(_t(payment, 'vPag'))),
    if (_positive(change)) pair('Troco R\$', _money(change)),
    rule(),
    center('Consulte pela chave de acesso em', style: strong),
    center(_t(supl, 'urlChave'), style: small),
    center(_groups(key), style: text),
    rule(),
    center(consumer, style: strong),
    center('NFC-e nº ${_t(ide, 'nNF')} Série ${_t(ide, 'serie')} ${_dateTime(_t(ide, 'dhEmi'))}', style: text),
    if (protocol != null) ...[
      center('Protocolo de autorização: ${_t(protocol, 'nProt')}', style: text),
      center('Data de autorização: ${_dateTime(_t(protocol, 'dhRecbto'))}', style: text),
    ] else
      center('Nota ainda sem autorização da Sefaz.', style: strong),
    if (_t(supl, 'qrCode').isNotEmpty) ...[
      pw.SizedBox(height: 4),
      pw.Center(child: pw.BarcodeWidget(barcode: pw.Barcode.qrCode(), data: _t(supl, 'qrCode'), width: 110, height: 110)),
    ],
    if (_positive(taxes)) ...[
      pw.SizedBox(height: 4),
      center('Tributos totais incidentes (Lei Federal 12.741/2012): R\$ ${_money(taxes)}', style: small),
    ],
    if (_t(inf.getElement('infAdic'), 'infCpl').isNotEmpty) ...[
      pw.SizedBox(height: 2),
      center(_t(inf.getElement('infAdic'), 'infCpl'), style: small),
    ],
  ];

  final document = pw.Document(title: 'DANFE NFC-e $key', author: _safe(_t(emit, 'xNome')));
  document.addPage(pw.Page(
    pageFormat: PdfPageFormat.roll80.copyWith(height: _height(items.length, payments.length)),
    margin: const pw.EdgeInsets.all(4 * PdfPageFormat.mm),
    build: (context) => pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.stretch, children: content),
  ));
  return document.save();
}

/// Altura da bobina para caber tudo numa página só: base, mais cada item e cada pagamento.
double _height(int items, int payments) => (130 + items * 8 + payments * 4) * PdfPageFormat.mm;

String _t(XmlElement? parent, String name) => parent?.findElements(name).firstOrNull?.innerText.trim() ?? '';

/// A fonte padrão do PDF (WinAnsi) não tem todos os sinais; troca os que faltam.
String _safe(String text) => text.replaceAll('·', '-').replaceAll('–', '-').replaceAll('—', '-').replaceAll(RegExp(r'[^\u0000-ÿ€]'), '?');

String _groups(String key) => [for (var i = 0; i < key.length; i += 4) key.substring(i, (i + 4).clamp(0, key.length))].join(' ');

bool _positive(String value) => (double.tryParse(value) ?? 0) > 0;

String _money(String value) {
  if (value.isEmpty) return '0,00';
  final cents = (double.parse(value) * 100).round();
  final whole = (cents.abs() ~/ 100).toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => '.');
  return '${cents < 0 ? '-' : ''}$whole,${(cents.abs() % 100).toString().padLeft(2, '0')}';
}

String _sum(String a, String b) => ((double.tryParse(a) ?? 0) + (double.tryParse(b) ?? 0)).toStringAsFixed(2);

String _quantity(String value) {
  if (value.isEmpty) return '';
  final number = double.parse(value);
  return number == number.roundToDouble() ? number.toStringAsFixed(0) : number.toStringAsFixed(3).replaceAll('.', ',');
}

String _cnpj(String v) => v.length == 14 ? '${v.substring(0, 2)}.${v.substring(2, 5)}.${v.substring(5, 8)}/${v.substring(8, 12)}-${v.substring(12)}' : v;

/// CPF do consumidor com os dígitos do meio à vista, como no cupom do caixa.
String _maskedCpf(String v) => v.length == 11 ? '***.${v.substring(3, 6)}.${v.substring(6, 9)}-**' : v;

String _dateTime(String iso) => iso.length >= 16
    ? '${iso.substring(8, 10)}/${iso.substring(5, 7)}/${iso.substring(0, 4)} ${iso.substring(11, 16)}'
    : iso;

String _paymentName(String code) => switch (code) {
  '01' => 'Dinheiro',
  '02' => 'Cheque',
  '03' => 'Cartão de crédito',
  '04' => 'Cartão de débito',
  '05' => 'Crédito loja',
  '10' => 'Vale alimentação',
  '11' => 'Vale refeição',
  '12' => 'Vale presente',
  '13' => 'Vale combustível',
  '15' => 'Boleto',
  '16' => 'Depósito',
  '17' => 'PIX',
  '18' => 'Transferência',
  '19' => 'Programa de fidelidade',
  '90' => 'Sem pagamento',
  _ => 'Outros',
};
