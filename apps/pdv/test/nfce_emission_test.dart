import 'dart:convert';
import 'dart:io';

import 'package:farmaerp_pdv/core/error_display.dart';
import 'package:farmaerp_pdv/core/secret_store.dart';
import 'package:farmaerp_pdv/fiscal/nfce_credentials.dart';
import 'package:farmaerp_pdv/fiscal/nfce_emitter.dart';
import 'package:farmaerp_pdv/fiscal/nfce_resend.dart';
import 'package:farmaerp_pdv/fiscal/nfce_retransmitter.dart';
import 'package:farmaerp_pdv/fiscal/sefaz.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/receipt.dart';
import 'package:farmaerp_pdv/pos/sale_search_dialog.dart';
import 'package:farmaerp_pdv/ui/caps.dart' show caps;
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:farmaerp_pdv/ui/pdv_report.dart' show pdvTableFontSize;
import 'package:flutter_test/flutter_test.dart';

import 'pos_test.dart' show FakePrinter, hashFor;
import 'sefaz_test.dart' show FakeTransport, response;
import 'menu_helper.dart';

// Emissão da NFC-e na venda do caixa, com a Sefaz falsa: autorizada, recusada, sem resposta,
// sem certificado e produto sem tributação. Certificado, chave e CSC só de teste.
final _fixture = jsonDecode(File('test/fixtures/fiscal/entrega-certificado.json').readAsStringSync()) as Map<String, dynamic>;
final _terminalId = _fixture['terminalId'] as String;

const branchId = '019a0000-0000-7000-8000-000000000005';
const operatorId = '019a0000-0000-7000-8000-000000000009';
const supervisorId = '019a0000-0000-7000-8000-0000000000c7';
const dipirona = '019a0000-0000-7000-8000-000000000017';
const semTributacao = '019a0000-0000-7000-8000-000000000027';
const servico = '019a0000-0000-7000-8000-000000000031';
const brinde = '019a0000-0000-7000-8000-000000000032';
const semReforma = '019a0000-0000-7000-8000-000000000033';
const seriesId = '019a0000-0000-7000-8000-0000000000e1';

class _Store implements SecretStore {
  final values = <String, String>{};
  @override
  String get kind => 'system';
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _Api implements TerminalApi {
  @override
  Future<void> registerFiscalKey({required String accessToken, required String publicKey, required String signature}) async {}

  @override
  Future<Map<String, dynamic>> nfceCredentials({required String accessToken}) async =>
      {'credentialVersion': _fixture['credentialVersion'], 'validTo': '2030-01-01T00:00:00Z', 'envelope': _fixture['envelope']};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

PullItem product(String id, int code, String name, String barcode, {List<Map<String, dynamic>> taxes = const [], Map<String, dynamic> extra = const {}}) => PullItem(
  type: 'product',
  id: id,
  data: {
    'code': code, 'name': name, 'status': 'active', 'price': 12.9, 'fraction_quantity': 1, 'batch_required': false,
    'ncm': '30049099', 'cest': '1300100', 'unit': 'FR',
    'barcodes': [{'id': id.replaceFirst('7000', '7001'), 'code': barcode, 'is_primary': true, 'fraction_quantity': null}],
    'taxes': taxes,
    ...extra,
  },
);

Future<LocalDatabase> seeded(
  String pin, {
  String? credentialVersion,
  bool enabled = true,
  bool ibsCbs = false,
  int regime = 1,
  Map<String, dynamic>? responsible,
  bool? saleWhatsapp,
  List<String> operatorPermissions = const ['sales.sell'],
}) async {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 8, until: '10', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {
          'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181', 'state_registration': '110042490114', 'state': 'SP',
          'street': 'Rua das Flores', 'street_number': '100', 'district': 'Centro', 'city': 'São Paulo', 'city_code': '3550308',
          'postal_code': '01001000',
        },
        'company': {'legal_name': 'FARMACIA DEMONSTRACAO LTDA', 'trade_name': 'Farmácia Demonstração', 'tax_regime': regime, 'ibs_cbs': ibsCbs},
        'nfce': {
          'enabled': enabled, 'environment': 2, 'contingency_hours': 24, 'credential_version': credentialVersion ?? _fixture['credentialVersion'],
          'technical_responsible': ?responsible,
        },
        'series': [{'id': seriesId, 'model': '65', 'series': 1, 'initial_number': 1, 'last_used_number': 41}],
        'last_sale_number': null,
        'sale_whatsapp': ?saleWhatsapp,
        'fixed_seller_id': operatorId,
      }),
      PullItem(type: 'user', id: operatorId, data: {
        'code': 3, 'name': 'Operador Centro', 'is_admin': false, 'roles': const [], 'permissions': operatorPermissions,
        'limits': const {}, 'pin_hash': pin,
      }),
      PullItem(type: 'user', id: supervisorId, data: {
        'code': 7, 'name': 'Gerente Centro', 'is_admin': false, 'roles': const [], 'permissions': const ['sales.sell', 'fiscal.cancel'],
        'limits': const {}, 'pin_hash': pin,
      }),
      product(dipirona, 1, 'Dipirona Sódica 500 mg', '7890000000017', taxes: [
        {'id': '019a0000-0000-7000-8000-0000000000d1', 'valid_from': '2026-01-01', 'cfop': '5405', 'origin': 0, 'icms_csosn': '500', 'icms_cst': '60',
         'pis_cst': '04', 'cofins_cst': '04', 'ibs_cbs_cst': '000', 'class_trib': '000001', 'ibs_state_rate': 0.1, 'ibs_city_rate': 0,
         'cbs_rate': 0.9},
      ]),
      // Tributado sem o IBS/CBS no Catálogo.
      product(semReforma, 5, 'Produto sem reforma', '7890000000055', taxes: [
        {'id': '019a0000-0000-7000-8000-0000000000d5', 'valid_from': '2026-01-01', 'cfop': '5405', 'origin': 0, 'icms_csosn': '500', 'icms_cst': '60',
         'pis_cst': '04', 'cofins_cst': '04'},
      ]),
      product(semTributacao, 2, 'Produto sem tributação', '7890000000024'),
      // Serviço (taxa de entrega): sem NCM nem tributação de mercadoria, fica fora da nota.
      product(servico, 3, 'Taxa de entrega', '7890000000031', extra: {'kind': 'service', 'price': 5, 'ncm': null, 'cest': null}),
      product(brinde, 4, 'Brinde da loja', '7890000000048', extra: {'kind': 'gift'}),
      const PullItem(type: 'stock', id: dipirona, data: {'quantity': 50, 'batches': []}),
      const PullItem(type: 'stock', id: semTributacao, data: {'quantity': 50, 'batches': []}),
      const PullItem(type: 'stock', id: semReforma, data: {'quantity': 50, 'batches': []}),
    ]),
    now: DateTime(2026, 11, 26, 12),
  );
  return database;
}

void main() {
  late String pin;
  late LocalDatabase database;
  late FakeTransport transport;
  /// Resposta da Sefaz falsa para as vendas (muda no meio do teste).
  late String Function() sefazReply;
  late PosController controller;

  setUpAll(() async => pin = await hashFor('2468'));

  Future<void> setUpPos({
    String? credentialVersion,
    bool withCredentials = true,
    bool enabled = true,
    bool ibsCbs = false,
    int regime = 1,
    Map<String, dynamic>? responsible,
    bool? saleWhatsapp,
    bool simulate = false,
    Future<Map<String, dynamic>> Function(String documentId, String reason, String supervisorId)? cancelNfce,
    Future<void> Function()? syncNow,
    DateTime Function()? clock,
    List<String> operatorPermissions = const ['sales.sell'],
    Future<Map<String, dynamic>> Function(String userId, Map<String, String> filter)? searchSales,
    Future<Map<String, dynamic>> Function(String userId, String kind, String id)? fetchSaleDetail,
    Future<Map<String, dynamic>> Function(String userId, String saleId, String print)? fetchSalePrint,
    FakePrinter? printer,
  }) async {
    database = await seeded(
      pin,
      credentialVersion: credentialVersion,
      enabled: enabled,
      ibsCbs: ibsCbs,
      regime: regime,
      responsible: responsible,
      saleWhatsapp: saleWhatsapp,
      operatorPermissions: operatorPermissions,
    );
    addTearDown(database.close);
    final store = _Store()..values['terminal_fiscal_seed'] = _fixture['seed'] as String;
    final credentials = NfceCredentialService(api: _Api(), database: database, store: store);
    if (withCredentials) {
      await credentials.refresh(accessToken: 't', terminalId: _terminalId, sign: (m) async => 'assinado');
    }
    sefazReply = () => response();
    transport = FakeTransport(() => sefazReply());
    controller = PosController(
      nfce: NfceEmitter(
        database: database,
        credentials: credentials,
        sefaz: SefazClient(transport: transport),
        terminalId: () => _terminalId,
        appVersion: '0.2.4',
        simulate: simulate,
      ),
      database: database,
      auth: PosAuth(database: database),
      printer: () => printer ?? FakePrinter(),
      terminalNumber: () => 1,
      cancelNfce: cancelNfce,
      searchSales: searchSales,
      fetchSaleDetail: fetchSaleDetail,
      fetchSalePrint: fetchSalePrint,
      syncNow: syncNow,
      clock: clock,
    );
    await controller.login('3', '2468');
    controller.openShift(0);
  }

  Future<String> sell(String barcode) async {
    controller.scan(barcode);
    controller.startPayment();
    controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: 2000));
    await controller.finish();
    final sale = database.nextOutboxBatch().where((item) => item.kind == 'sale').last;
    return sale.payload['id']! as String;
  }

  String? noticeCode() => controller.notice?.reference.replaceFirst('Código ', '');
  /// O motivo da nota pendente que subiu para a central, da venda.
  Map<String, dynamic>? pendingOf(String saleId) =>
      database.nextOutboxBatch().where((item) => item.kind == 'nfce_pending' && item.payload['sale_id'] == saleId).firstOrNull?.payload;

  test('autorizada: guarda o nfeProc, sobe depois da venda, imprime o DANFE com o QR Code e a série anda', () async {
    await setUpPos();
    final saleId = await sell('7890000000017');
    expect(noticeCode(), isNull);
    expect(pendingOf(saleId), isNull);
    final nfce = database.nfceOfSale(saleId)!;
    expect([nfce.status, nfce.series, nfce.number, nfce.protocol], ['authorized', 1, 42, '135260000000123']);
    expect(nfce.accessKey, matches(RegExp(r'^35\d{4}11222333000181650010000000421\d{9}$')));
    expect(nfce.xml, startsWith('<?xml version="1.0" encoding="UTF-8"?><nfeProc'));
    expect(nfce.xml, contains('<protNFe versao="4.00">'));
    expect(controller.info, contains('NFC-e 42 autorizada'));

    // A Sefaz recebeu a nota da venda: SP homologação, com o valor e o CPF ausente.
    final sent = transport.calls.single;
    expect(sent.$1.host, 'homologacao.nfce.fazenda.sp.gov.br');
    expect(sent.$2, contains('<vNF>12.90</vNF>'));
    // A unidade do produto vai na nota.
    expect(sent.$2, contains('<uCom>FR</uCom>'));
    expect(sent.$2, contains('<uTrib>FR</uTrib>'));
    expect(sent.$2, contains('<tPag>01</tPag><vPag>20.00</vPag>'));
    expect(sent.$2, contains('<vTroco>7.10</vTroco>'));

    // Na outbox: a venda, depois a nota.
    final kinds = database.nextOutboxBatch().map((item) => item.kind).where((kind) => kind == 'sale' || kind == 'nfce').toList();
    expect(kinds, ['sale', 'nfce']);
    final payload = database.nextOutboxBatch().firstWhere((item) => item.kind == 'nfce').payload;
    expect(payload, containsPair('sale_id', saleId));
    expect(payload, containsPair('status', 'authorized'));
    expect(payload, containsPair('series', 1));

    final receipt = controller.lastSale!.lines;
    expect(receiptTexts(receipt), containsAll(['DANFE NFC-e - Documento Auxiliar da', 'EMITIDA EM AMBIENTE DE HOMOLOGAÇÃO', 'CONSUMIDOR NÃO IDENTIFICADO']));
    expect(receiptTexts(receipt), isNot(contains('COMPROVANTE DE VENDA - NÃO É DOCUMENTO FISCAL')));
    expect(receipt.singleWhere((line) => line.qr).text, nfce.qrCode);
    expect(receiptTexts(receipt), contains('NFC-e nº 42 Série 1 ${_moment(nfce.emittedAt)}'));

    // Próxima venda: número seguinte.
    final next = await sell('7890000000017');
    expect(database.nfceOfSale(next)!.number, 43);
  });

  test('compra por e-mail: o cliente autorizou e a filial envia, o aviso diz para onde vai (mascarado)', () async {
    await setUpPos();
    controller.cart.customer = const SaleCustomer(id: '019a0000-0000-7000-8000-0000000000c9', name: 'Joana Fictícia', code: 12, purchaseEmailTo: 'j***@gmail.com');
    await sell('7890000000017');
    expect(controller.info, endsWith('A nota vai por e-mail para j***@gmail.com.'));
    // Sem a autorização (ou com a filial sem enviar), a central não manda o endereço e não há aviso.
    controller.cart.customer = const SaleCustomer(id: '019a0000-0000-7000-8000-0000000000c9', name: 'Joana Fictícia', code: 12);
    await sell('7890000000017');
    expect(controller.info, isNot(contains('e-mail')));
  });

  group('nota por WhatsApp', () {
    const id = '019a0000-0000-7000-8000-0000000000c9';
    const authorized = SaleCustomer(id: id, name: 'Joana Fictícia', code: 12, whatsappPhoneEnd: '4321');
    Future<String> infoFor(SaleCustomer? customer) async {
      controller.cart.customer = customer;
      await sell('7890000000017');
      return controller.info!;
    }

    test('filial envia e o cliente autorizou: o aviso diz só o final do telefone; com e-mail, uma frase só', () async {
      await setUpPos(saleWhatsapp: true);
      expect(await infoFor(authorized), endsWith('autorizada. A nota vai por WhatsApp para o final 4321.'));
      expect(
        await infoFor(const SaleCustomer(id: id, name: 'Joana Fictícia', code: 12, purchaseEmailTo: 'j***@gmail.com', whatsappPhoneEnd: '4321')),
        endsWith('autorizada. A nota vai por e-mail para j***@gmail.com e por WhatsApp para o final 4321.'),
      );
    });

    test('sem a autorização do cliente ou sem cliente: sem aviso', () async {
      await setUpPos(saleWhatsapp: true);
      expect(await infoFor(const SaleCustomer(id: id, name: 'Joana Fictícia', code: 12)), isNot(contains('A nota vai')));
      expect(await infoFor(null), isNot(contains('A nota vai')));
    });

    test('filial desligada, ou central antiga sem o campo: sem aviso', () async {
      await setUpPos(saleWhatsapp: false);
      expect(await infoFor(authorized), isNot(contains('WhatsApp')));
      await setUpPos();
      expect(await infoFor(authorized), isNot(contains('WhatsApp')));
    });

    test('venda sem documento fiscal ou com a nota recusada: sem aviso', () async {
      await setUpPos(saleWhatsapp: true, enabled: false);
      expect(await infoFor(authorized), isNot(contains('WhatsApp')));
      await setUpPos(saleWhatsapp: true);
      sefazReply = () => response(status: '539', reason: 'Duplicidade de NF-e');
      expect(await infoFor(authorized), isNot(contains('WhatsApp')));
    });

    test('nota em contingência: avisa (a central manda quando a Sefaz autorizar)', () async {
      await setUpPos(saleWhatsapp: true);
      sefazReply = () => throw const SocketException('sem rede');
      expect(await infoFor(authorized), endsWith('A nota vai por WhatsApp para o final 4321.'));
    });

    test('o final do telefone desce com o cliente e fica guardado; central antiga não manda e fica vazio', () async {
      await setUpPos();
      const data = {'code': 12, 'person_type': 'individual', 'name': 'Joana Fictícia', 'document': '11144477735'};
      database.saveCustomer(const PullItem(type: 'customer', id: id, data: {...data, 'whatsapp_phone_end': '4321'}));
      expect(SaleCustomer.fromData(id, database.customerById(id)!).whatsappPhoneEnd, '4321');
      database.saveCustomer(const PullItem(type: 'customer', id: id, data: data));
      expect(SaleCustomer.fromData(id, database.customerById(id)!).whatsappPhoneEnd, isNull);
    });
  });

  test('recusada: a venda conclui com a nota pendente e o aviso FA736; o comprovante não é fiscal', () async {
    await setUpPos();
    transport = FakeTransport(() => response(status: '539', reason: 'Duplicidade de NF-e'));
    final saleId = await sellWith(controller, database, transport, '7890000000017');
    expect(noticeCode(), 'FA736');
    final nfce = database.nfceOfSale(saleId)!;
    expect([nfce.status, nfce.statusCode, nfce.reason, nfce.protocol], ['rejected', '539', 'Duplicidade de NF-e', null]);
    expect(nfce.xml, startsWith('<NFe xmlns="http://www.portalfiscal.inf.br/nfe">'));
    expect(controller.lastSale!.lines.map((line) => line.text), containsAll(['COMPROVANTE DE VENDA - NÃO É DOCUMENTO FISCAL', 'Nota fiscal pendente de emissão.']));
    expect(controller.lastSale!.lines.where((line) => line.qr), isEmpty);
    expect(controller.info, 'Venda ${controller.lastSale!.code} concluída.');
  });

  test('sem resposta da Sefaz: contingência offline com o mesmo número, DANFE de contingência e aviso FA739', () async {
    await setUpPos();
    final saleId = await sellWith(controller, database, FakeTransport(() => throw const SocketException('sem rede')), '7890000000017');
    expect(noticeCode(), 'FA739');
    final nfce = database.nfceOfSale(saleId)!;
    expect([nfce.status, nfce.emissionType, nfce.number], ['contingency', 9, 42]);
    // Chave com tpEmis 9; a nota traz a hora e o motivo da contingência.
    expect(nfce.accessKey.substring(34, 35), '9');
    expect(nfce.xml, contains('<tpEmis>9</tpEmis>'));
    expect(nfce.xml, contains('<xJust>Sem comunicacao com a Sefaz no momento da venda</xJust>'));
    expect(nfce.xml, contains('<dhCont>'));
    final receipt = controller.lastSale!.lines;
    expect(receiptTexts(receipt), containsAll(['DANFE NFC-e - Documento Auxiliar da', 'EMITIDA EM CONTINGÊNCIA', 'Pendente de autorização']));
    expect(receipt.singleWhere((line) => line.qr).text, nfce.qrCode);
    final payload = database.nextOutboxBatch().lastWhere((item) => item.kind == 'nfce').payload;
    expect([payload['status'], payload['emission_type']], ['contingency', 9]);
  });

  test('retransmissão: consulta antes; envia o que a Sefaz não tem; 204 pega o protocolo pela consulta; cancelada e recusada', () async {
    await setUpPos();
    final first = await sellWith(controller, database, FakeTransport(() => throw const SocketException('sem rede')), '7890000000017');
    final second = await sellWith(controller, database, FakeTransport(() => throw const SocketException('sem rede')), '7890000000017');
    final third = await sellWith(controller, database, FakeTransport(() => throw const SocketException('sem rede')), '7890000000017');
    final fourth = await sellWith(controller, database, FakeTransport(() => throw const SocketException('sem rede')), '7890000000017');
    final emitter = controller.nfce!;
    NfceRetransmitter retransmitter(SefazTransport transport) => NfceRetransmitter(
      database: database,
      credentials: emitter.credentials,
      sefaz: SefazClient(transport: transport),
      terminalId: emitter.terminalId,
    );

    // Ainda sem resposta: nada muda, para na primeira (na consulta).
    final offline = FakeTransport(() => throw const SocketException('sem rede'));
    expect(await retransmitter(offline).tick(), 0);
    expect(offline.calls, hasLength(1));
    expect(offline.calls.single.$1.path, contains('Consulta'));
    expect(database.nfceOfSale(first)!.status, 'contingency');

    // Volta a internet. Por nota, na ordem: (1) não consta, envia, autoriza; (2) não consta, envia,
    // 204 (já estava lá), consulta e pega o protocolo; (3) cancelada pela retaguarda; (4) recusada.
    final keys = [first, second, third, fourth].map((sale) => database.nfceOfSale(sale)!.accessKey).toList();
    late final RoutingTransport online;
    online = RoutingTransport((url, body) {
      final key = keys.firstWhere(body.contains, orElse: () => '');
      final consult = url.path.contains('Consulta');
      if (key == keys[0]) return consult ? consultResponse('217') : response();
      if (key == keys[1]) {
        if (!consult) return response(status: '204', reason: 'Duplicidade de NF-e');
        final asked = online.calls.where((call) => call.$2.contains(keys[1]) && call.$1.path.contains('Consulta')).length;
        return asked == 1 ? consultResponse('217') : consultResponse('100');
      }
      if (key == keys[2]) return consultResponse('101');
      return consult ? consultResponse('217') : response(status: '778', reason: 'NCM inexistente');
    });
    expect(await retransmitter(online).tick(), 4);
    final authorized = database.nfceOfSale(first)!;
    expect([authorized.status, authorized.protocol, authorized.emissionType], ['authorized', '135260000000123', 9]);
    expect(authorized.xml, startsWith('<?xml version="1.0" encoding="UTF-8"?><nfeProc'));
    final duplicate = database.nfceOfSale(second)!;
    expect([duplicate.status, duplicate.protocol], ['authorized', '135260000000777']);
    expect(duplicate.xml, contains('<nProt>135260000000777</nProt>'));
    expect(database.nfceOfSale(third)!.status, 'canceled');
    expect([database.nfceOfSale(fourth)!.status, database.nfceOfSale(fourth)!.statusCode], ['rejected', '778']);
    // A cancelada não foi enviada (só consultada).
    expect(online.calls.where((call) => call.$2.contains(keys[2]) && !call.$1.path.contains('Consulta')), isEmpty);
    // A nota sobe de novo com o mesmo id e a situação nova.
    final updates = database.nextOutboxBatch().where((item) => item.kind == 'nfce' && item.payload['id'] == authorized.id).toList();
    expect(updates.map((item) => item.payload['status']), ['contingency', 'authorized']);
    // Nada mais a transmitir.
    expect(database.nfceToTransmit(), isEmpty);
    expect(await retransmitter(online).tick(), 0);
  });


  test('cancelar a última venda: supervisor com a permissão, venda na central, a central cancela e a nota fica cancelada', () async {
    final asked = <List<String>>[];
    var now = DateTime.parse('2026-11-26T15:10:00-03:00');
    Object? failure;
    Map<String, dynamic> answer = const {'cash': 10, 'cash_refund': 'same_session'};
    // Sincronizar = a fila sobe (marcada como enviada).
    var synced = false;
    await setUpPos(
      cancelNfce: (documentId, reason, supervisorId) async {
        asked.add([documentId, reason, supervisorId]);
        if (failure != null) throw failure;
        return answer;
      },
      // Dez minutos depois da autorização (a Sefaz falsa autoriza às 15:00).
      clock: () => now,
      syncNow: () async {
        if (!synced) return;
        final batch = database.nextOutboxBatch();
        database.markSent(batch, [for (final item in batch) PushResult(id: item.id, status: 'applied', result: 'applied')], now: DateTime.now());
      },
    );
    await sell('7890000000017');
    final saleId = controller.lastSale!.saleId!;
    final document = controller.cancelableNfce!;
    expect(document.status, 'authorized');
    // Passados os 30 minutos da autorização, não oferece mais.
    now = DateTime.parse('2026-11-26T15:31:00-03:00');
    expect(controller.cancelableNfce, isNull);
    now = DateTime.parse('2026-11-26T15:10:00-03:00');

    // Motivo curto; o próprio operador; quem não tem a permissão.
    expect(await controller.cancelLastSale(reason: 'curto', supervisorCode: '7', supervisorPin: '2468'), isFalse);
    expect(noticeCode(), 'FA005');
    expect(await controller.cancelLastSale(reason: 'Cliente desistiu da compra', supervisorCode: '3', supervisorPin: '2468'), isFalse);
    expect(noticeCode(), 'FA757');
    // A venda ainda está na fila: espera a central receber.
    expect(await controller.cancelLastSale(reason: 'Cliente desistiu da compra', supervisorCode: '7', supervisorPin: '2468'), isFalse);
    expect(noticeCode(), 'FA756');
    expect(asked, isEmpty);

    // Sem resposta da central: avisa que pode ter sido feito (pedir de novo é seguro).
    synced = true;
    failure = const ApiException('FA001');
    expect(await controller.cancelLastSale(reason: 'Cliente desistiu da compra', supervisorCode: '7', supervisorPin: '2468'), isFalse);
    expect(controller.info, startsWith('Sem resposta da central'));
    expect(database.nfceOfSale(saleId)!.status, 'authorized');

    // Liberação à distância: sem a permissão não vale; com ela, a central recebe quem liberou.
    controller.useRemoteRelease(database.userById(operatorId));
    expect(await controller.cancelLastSale(reason: 'Cliente desistiu da compra', supervisorCode: '', supervisorPin: ''), isFalse);
    expect(noticeCode(), 'FA757');
    final before = asked.length;
    controller.useRemoteRelease(database.userById(supervisorId));
    expect(await controller.cancelLastSale(reason: 'Cliente desistiu da compra', supervisorCode: '', supervisorPin: ''), isFalse);
    expect([asked.length, asked.last[2]], [before + 1, supervisorId]);

    // A central cancela.
    failure = null;
    expect(await controller.cancelLastSale(reason: 'Cliente desistiu da compra', supervisorCode: '7', supervisorPin: '2468'), isTrue);
    expect(asked.last, [document.id, 'Cliente desistiu da compra', supervisorId]);
    expect(database.nfceOfSale(saleId)!.status, 'canceled');
    expect(controller.info, contains('Devolva o dinheiro ao cliente pela gaveta'));
    expect(controller.info, contains('Cartão ou PIX: estorne'));
    // O botão some.
    expect(controller.cancelableNfce, isNull);
    expect(controller.lastSaleCanceled, isTrue);
  });

  test('a central já tinha cancelado (resposta perdida): avisa e lembra de devolver o que foi pago', () async {
    final now = DateTime.parse('2026-11-26T15:10:00-03:00');
    var calls = 0;
    await setUpPos(
      cancelNfce: (documentId, reason, supervisorId) async {
        calls += 1;
        if (calls == 1) throw const ApiException('FA001');
        return const {'already': true};
      },
      clock: () => now,
      syncNow: () async {
        final batch = database.nextOutboxBatch();
        database.markSent(batch, [for (final item in batch) PushResult(id: item.id, status: 'applied', result: 'applied')], now: DateTime.now());
      },
    );
    await sell('7890000000017');
    final saleId = controller.lastSale!.saleId!;
    expect(await controller.cancelLastSale(reason: 'Cliente desistiu da compra', supervisorCode: '7', supervisorPin: '2468'), isFalse);
    expect(controller.info, 'Sem resposta da central. Tente de novo: se a venda já tiver sido cancelada, o caixa avisa.');
    expect(await controller.cancelLastSale(reason: 'Cliente desistiu da compra', supervisorCode: '7', supervisorPin: '2468'), isTrue);
    expect(controller.info, allOf(contains('já estava cancelada'), contains('estorno na maquininha')));
    expect(database.nfceOfSale(saleId)!.status, 'canceled');
  });

  testWidgets('tela: sem internet não oferece cancelar; cancelada, some o cancelar e o reimprimir', (tester) async {
    final now = DateTime.parse('2026-11-26T15:10:00-03:00');
    await tester.runAsync(() async {
      await setUpPos(
        cancelNfce: (documentId, reason, supervisorId) async => const {'cash': 10, 'cash_refund': 'same_session'},
        clock: () => now,
        syncNow: () async {
          final batch = database.nextOutboxBatch();
          database.markSent(batch, [for (final item in batch) PushResult(id: item.id, status: 'applied', result: 'applied')], now: DateTime.now());
        },
      );
      await sell('7890000000017');
    });
    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller, online: false)));
    expect(find.byKey(const Key('reprint')), findsOneWidget);
    expect(find.byKey(const Key('cancel-sale')), findsNothing);
    await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
    expect(find.byKey(const Key('cancel-sale')), findsOneWidget);
    await tester.runAsync(() => controller.cancelLastSale(reason: 'Cliente desistiu da compra', supervisorCode: '7', supervisorPin: '2468'));
    await tester.pump();
    expect(find.byKey(const Key('cancel-sale')), findsNothing);
    expect(find.byKey(const Key('reprint')), findsNothing);
  });

  group('consulta de vendas', () {
    Future<void> markSent() async {
      final batch = database.nextOutboxBatch();
      database.markSent(batch, [for (final item in batch) PushResult(id: item.id, status: 'applied', result: 'applied')], now: DateTime.now());
    }

    test('só com a permissão: passa quem está no caixa e o filtro; sem internet vira o aviso de conexão', () async {
      final asked = <(String, Map<String, String>)>[];
      Object? failure;
      Future<Map<String, dynamic>> search(String userId, Map<String, String> filter) async {
        asked.add((userId, filter));
        if (failure != null) throw failure;
        return {'rows': const [], 'truncated': false};
      }

      await setUpPos(searchSales: search);
      expect(controller.canSearchSales, isFalse);
      expect((await controller.loadSaleSearch({'from': 'a'})).code, 'FA002');
      expect(asked, isEmpty);

      await setUpPos(searchSales: search, operatorPermissions: const ['sales.sell', 'pdv.sales_search']);
      expect(controller.canSearchSales, isTrue);
      final result = await controller.loadSaleSearch({'from': 'a', 'to': 'b'});
      expect(result.code, isNull);
      expect(asked.single.$1, operatorId);
      expect(asked.single.$2, {'from': 'a', 'to': 'b'});
      failure = const ApiException('FA001');
      expect((await controller.loadSaleSearch({'from': 'a'})).code, 'FA984');
      failure = const ApiException('FA709');
      expect((await controller.loadSaleSearch({'from': 'a'})).code, 'FA709');
    });

    test('cancela uma venda anterior deste caixa; venda de outro caixa não se cancela daqui', () async {
      final asked = <String>[];
      final now = DateTime.parse('2026-11-26T15:10:00-03:00');
      await setUpPos(
        cancelNfce: (documentId, reason, supervisorId) async {
          asked.add(documentId);
          return const {'cash': 10, 'cash_refund': 'same_session'};
        },
        clock: () => now,
        syncNow: markSent,
      );
      final first = await sell('7890000000017');
      final firstCode = controller.lastSale!.code;
      await sell('7890000000017');
      // O botão da última venda não alcança a primeira; a consulta sim.
      expect(controller.cancelableDocument(first), isNotNull);
      expect(controller.cancelableDocument('019a0000-0000-7000-8000-00000000ffff'), isNull);
      expect(
        await controller.cancelSale(saleId: first, saleCode: firstCode, reason: 'Cliente desistiu da compra', supervisorCode: '7', supervisorPin: '2468'),
        isTrue,
      );
      expect(asked.single, database.nfceOfSale(first)!.id);
      expect(database.nfceOfSale(first)!.status, 'canceled');
      expect(controller.info, contains('Venda $firstCode cancelada'));
      // A última venda continua cancelável pelo botão de sempre.
      expect(controller.lastSaleCanceled, isFalse);
      expect(controller.cancelableNfce, isNotNull);
      expect(controller.cancelableDocument(first), isNull);
    });

    test('reimprime a nota de uma venda deste caixa', () async {
      final printer = FakePrinter();
      await setUpPos(printer: printer);
      final saleId = await sell('7890000000017');
      final code = controller.lastSale!.code;
      printer.printed.clear();
      expect(await controller.reprintSale(saleId, code), isTrue);
      expect(printer.printed[code]!.singleWhere((line) => line.qr).text, database.nfceOfSale(saleId)!.qrCode);
      // Segunda via completa, da nota guardada: empresa, itens em colunas, total, pagamento e o bloco fiscal.
      final again = receiptTexts(printer.printed[code]!);
      expect(again, containsAll(['Farmácia Demonstração', '2ª via (reimpressão)', 'DANFE NFC-e - Documento Auxiliar da']));
      expect(again, contains(startsWith('# CÓD DESCRIÇÃO')));
      // Em homologação o primeiro item da nota leva o nome exigido pela Sefaz (a 2ª via lê o XML).
      expect(again, contains('1 1   NOTA FISCAL EMITIDA EM AMBIENT...   1 12,90      12,90'));
      expect(again, contains(allOf(startsWith('TOTAL'), endsWith(r'R$ 12,90'))));
      expect(again, contains(allOf(startsWith('Dinheiro'), endsWith(r'R$ 20,00'))));
      expect(again, contains(allOf(startsWith('Troco'), endsWith(r'R$ 7,10'))));
      expect(await controller.reprintSale('019a0000-0000-7000-8000-00000000ffff', 'X'), isFalse);
    });

    test('reimprime venda de outro caixa ou loja com a nota guardada na central; cancelada não', () async {
      final printer = FakePrinter();
      final asked = <(String, String, String)>[];
      Map<String, dynamic>? central;
      Object? failure;
      await setUpPos(
        printer: printer,
        operatorPermissions: const ['sales.sell', 'pdv.sales_search'],
        fetchSalePrint: (userId, saleId, print) async {
          asked.add((userId, saleId, print));
          if (failure != null) throw failure;
          return central!;
        },
      );
      final saleId = await sell('7890000000017');
      final local = database.nfceOfSale(saleId)!;
      // A nota deste caixa sai daqui, sem perguntar à central.
      expect(await controller.reprintSale(saleId, controller.lastSale!.code), isTrue);
      expect(asked, isEmpty);
      // Outra venda (de outro caixa): a central devolve a nota como ela guardou (o XML autorizado).
      const otherSale = '019a0000-0000-7000-8000-00000000ff01';
      central = {...local.toPayload(), 'sale_id': otherSale, 'sale_code': '2-000009'};
      printer.printed.clear();
      expect(await controller.reprintSale(otherSale, '2-000009'), isTrue);
      expect(asked.single, (operatorId, otherSale, 'reprint'));
      final lines = printer.printed['2-000009']!;
      // O QR Code e a consulta vêm do XML, iguais aos da nota impressa no caixa que vendeu.
      expect(lines.singleWhere((line) => line.qr).text, local.qrCode);
      final texts = receiptTexts(lines);
      expect(texts, containsAll(['Farmácia Demonstração', '2ª via (reimpressão)', local.consultUrl]));
      expect(texts, contains(allOf(startsWith('TOTAL'), endsWith(r'R$ 12,90'))));
      // A central recusa (cancelada, sem nota): o aviso com o código.
      failure = const ApiException('FA345');
      expect(await controller.reprintSale(otherSale, '2-000009'), isFalse);
      expect(noticeCode(), 'FA345');
      // Nota deste caixa já cancelada: nem pergunta.
      database.updateNfce(local.copyWith(status: 'canceled'), now: DateTime(2026, 11, 26, 12, 30));
      asked.clear();
      expect(await controller.reprintSale(saleId, 'X'), isFalse);
      expect([noticeCode(), asked], ['FA345', isEmpty]);
    });

    testWidgets('tela: filtros, lista, detalhe com o lote do item e as ações da venda deste caixa', (tester) async {
      var now = DateTime.parse('2026-11-26T15:10:00-03:00');
      final searched = <Map<String, String>>[];
      late String saleId;
      late String code;
      await tester.runAsync(() async {
        await setUpPos(
          operatorPermissions: const ['sales.sell', 'pdv.sales_search'],
          cancelNfce: (documentId, reason, supervisorId) async => const {'cash': 10, 'cash_refund': 'same_session'},
          clock: () => now,
          syncNow: markSent,
          searchSales: (userId, filter) async {
            searched.add(filter);
            return {
              'truncated': false,
              'rows': [
                {
                  'kind': 'sale', 'id': saleId, 'type': 'nfce', 'code': code, 'at': '2026-11-26T18:00:00Z', 'status': 'authorized', 'print_outcome': 'stuck',
                  'total': 12.9, 'mine': true, 'terminal': 'Caixa 1', 'customer_name': null, 'seller_name': 'Operador Centro',
                  'operator_name': 'Operador Centro', 'payments': ['cash'], 'series': 1, 'number': 42, 'simulated': false,
                },
                {
                  'kind': 'quote', 'id': '019a0000-0000-7000-8000-0000000000aa', 'type': 'quote', 'code': 'O-7', 'at': '2026-11-26T17:00:00Z',
                  'status': 'open', 'total': 10, 'mine': false, 'terminal': 'Caixa 2', 'payments': null,
                },
              ],
            };
          },
          fetchSaleDetail: (userId, kind, id) async => {
            'kind': 'sale', 'id': saleId, 'code': code, 'at': '2026-11-26T18:00:00Z', 'status': 'authorized', 'type': 'nfce', 'mine': true,
            'subtotal': 12.9, 'discount_total': 0, 'total': 12.9,
            'document': {'model': '65', 'series': 1, 'number': 42, 'access_key': '3526', 'status': 'authorized', 'protocol': '1352', 'simulated': false},
            'items': [
              {'line': 1, 'product_code': '1', 'product_name': 'Dipirona Sódica 500 mg', 'quantity': 1, 'unit_price': 12.9, 'discount': 0, 'total': 12.9,
               'returned_quantity': 0, 'batches': [{'batch_number': 'LT77', 'expires_on': '2090-01-31', 'quantity': 1}]},
              {'line': 2, 'product_code': '2', 'product_name': 'Produto sem lote', 'quantity': 2, 'unit_price': 1, 'discount': 0, 'total': 2,
               'returned_quantity': 0, 'batches': const []},
            ],
            'payments': [{'method': 'cash', 'amount': 20, 'change': 7.1}],
            'returns': const [],
          },
        );
        saleId = await sell('7890000000017');
        code = controller.lastSale!.code;
      });
      await tester.binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: SaleSearchDialog(controller: controller, now: () => DateTime(2026, 11, 26, 15, 10)))));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      // Abre buscando hoje, das 00:00 até o minuto atual (inteiro).
      expect(searched.single, {
        'from': DateTime(2026, 11, 26).toUtc().toIso8601String(),
        'to': DateTime(2026, 11, 26, 15, 11).toUtc().toIso8601String(),
      });
      expect(find.byKey(Key('sales-row-$saleId')), findsOneWidget);
      // Comprovante parado: o alerta antes do código.
      expect(find.byKey(Key('sales-print-$saleId')), findsOneWidget);
      expect(find.text('CAIXA 2'), findsOneWidget);
      expect(find.byKey(const Key('sales-detail')), findsNothing);
      // Os filtros na mesma letra da grade de vendas embaixo.
      double? fieldSize(String key) =>
          tester.widget<EditableText>(find.descendant(of: find.byKey(Key(key)), matching: find.byType(EditableText))).style.fontSize;
      double? labelSize(String key) =>
          tester.widget<RichText>(find.descendant(of: find.byKey(Key(key)), matching: find.byType(RichText)).last).text.style?.fontSize; // o último: o texto (o ícone vem antes)
      final grid = tester.widget<DataTable>(find.descendant(of: find.byKey(const Key('sales-table')), matching: find.byType(DataTable)));
      expect(grid.dataTextStyle!.fontSize, pdvTableFontSize);
      for (final key in ['sales-from-date', 'sales-from-time', 'sales-to-date', 'sales-to-time']) {
        expect(fieldSize(key), pdvTableFontSize, reason: key);
      }
      for (final key in ['sales-type-nfce', 'sales-status-canceled', 'sales-all-branches', 'sales-search']) {
        expect(labelSize(key), pdvTableFontSize, reason: key);
      }

      // Filtros de tipo e situação vão juntos.
      await tester.tap(find.byKey(const Key('sales-type-nfce')));
      await tester.tap(find.byKey(const Key('sales-status-canceled')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('sales-search')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(searched.last, containsPair('types', 'nfce'));
      expect(searched.last, containsPair('statuses', 'canceled'));

      // Período inválido: avisa sem perguntar à central.
      await tester.enterText(find.byKey(const Key('sales-to-time')), '99:99');
      await tester.tap(find.byKey(const Key('sales-search')));
      await tester.pump();
      expect(find.byKey(const Key('sales-error')), findsOneWidget);
      expect(searched, hasLength(2));
      await tester.enterText(find.byKey(const Key('sales-to-time')), '15:10');
      await tester.tap(find.byKey(const Key('sales-search')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();

      // Clicar na venda: detalhe embaixo, com a tabela dos lotes de todos os itens à direita dos itens.
      await tester.tap(find.byKey(Key('sales-row-$saleId')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sales-detail')), findsOneWidget);
      expect(find.byKey(const Key('sales-batch-LT77')), findsOneWidget);
      expect(find.text('LOTES (1)'), findsOneWidget);
      // O produto aparece nos itens e na linha do lote.
      expect(find.textContaining('DIPIRONA SÓDICA'), findsNWidgets(2));
      expect(tester.getTopLeft(find.byKey(const Key('sales-batches'))).dx,
          greaterThan(tester.getTopRight(find.byKey(const Key('sales-items'))).dx));
      // Os dados da venda ficam no rodapé, embaixo das tabelas.
      expect(find.descendant(of: find.byKey(const Key('sales-facts')), matching: find.textContaining('PAGAMENTO: DINHEIRO')), findsOneWidget);
      expect(tester.getTopLeft(find.byKey(const Key('sales-facts'))).dy,
          greaterThan(tester.getBottomLeft(find.byKey(const Key('sales-items'))).dy));
      // Clicar no item sem lote: o lote continua na tabela.
      await tester.ensureVisible(find.byKey(const Key('sales-item-2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('sales-item-2')));
      await tester.pump();
      expect(find.byKey(const Key('sales-batch-LT77')), findsOneWidget);
      // Venda deste caixa, no prazo: cancelar (ligado) e reimprimir.
      expect(tester.widget<FilledButton>(find.byKey(const Key('sales-cancel'))).onPressed, isNotNull);
      expect(find.byKey(const Key('sales-cancel-reason')), findsNothing);
      expect(find.byKey(const Key('sales-reprint')), findsOneWidget);
      expect(find.byKey(const Key('sales-check-coupon')), findsOneWidget);
      // Passados os 30 minutos da NFC-e, o motivo manda usar a devolução; outro caixa diz onde cancelar.
      expect(controller.cancelBlockReason(saleId, mine: true), isNull);
      now = now.add(const Duration(minutes: 31));
      expect(controller.cancelBlockReason(saleId, mine: true), contains('30 minutos'));
      expect(controller.cancelBlockReason(saleId, mine: false), contains('outro caixa'));
    });

    testWidgets('tela: venda de outro caixa tem cancelar apagado com o porquê e não reimprime; sem internet mostra o aviso', (tester) async {
      await tester.runAsync(() async {
        await setUpPos(
          operatorPermissions: const ['sales.sell', 'pdv.sales_search'],
          cancelNfce: (documentId, reason, supervisorId) async => const {},
          searchSales: (userId, filter) async => {
            'truncated': true,
            'rows': [
              {'kind': 'sale', 'id': '019a0000-0000-7000-8000-0000000000bb', 'type': 'nfce', 'code': '2-000001', 'at': '2026-11-26T18:00:00Z',
               'status': 'authorized', 'total': 5, 'mine': false, 'terminal': 'Caixa 2', 'payments': ['pix']},
            ],
          },
          fetchSaleDetail: (userId, kind, id) async => {
            'kind': 'sale', 'id': id, 'code': '2-000001', 'status': 'authorized', 'mine': false, 'items': const [], 'payments': const [], 'returns': const [],
          },
        );
      });
      await tester.binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: SaleSearchDialog(controller: controller))));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.textContaining('DIMINUA O PERÍODO'), findsOneWidget);
      await tester.tap(find.byKey(const Key('sales-row-019a0000-0000-7000-8000-0000000000bb')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sales-detail')), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byKey(const Key('sales-cancel'))).onPressed, isNull);
      expect(find.byKey(const Key('sales-cancel-reason')), findsOneWidget);
      expect(find.textContaining('VENDA DE OUTRO CAIXA'), findsOneWidget);
      expect(find.byKey(const Key('sales-reprint')), findsNothing);

      await tester.runAsync(() async {
        await setUpPos(
          operatorPermissions: const ['sales.sell', 'pdv.sales_search'],
          searchSales: (userId, filter) async => throw const ApiException('FA001'),
        );
      });
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: SaleSearchDialog(key: UniqueKey(), controller: controller))));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sales-error')), findsOneWidget);
      expect(find.textContaining(caps(ErrorDisplay.fromCode('FA984').message)), findsOneWidget);
    });

    testWidgets('tela: todas as lojas; venda de outra loja reimprime pela central e imprime o cupom de conferência', (tester) async {
      final searched = <Map<String, String>>[];
      final asked = <(String, String)>[];
      const otherId = '019a0000-0000-7000-8000-0000000000cc';
      final printer = FakePrinter();
      await tester.runAsync(() async {
        await setUpPos(
          printer: printer,
          operatorPermissions: const ['sales.sell', 'pdv.sales_search'],
          searchSales: (userId, filter) async {
            searched.add(filter);
            return {
              'truncated': false,
              'rows': [
                {'kind': 'sale', 'id': otherId, 'type': 'nfce', 'code': '5-000002', 'at': '2026-11-26T18:00:00Z', 'status': 'returned',
                 'total': 5, 'mine': false, 'here': false, 'branch': 'Loja Norte', 'terminal': 'Caixa 5', 'payments': ['pix']},
              ],
            };
          },
          fetchSaleDetail: (userId, kind, id) async => {
            'kind': 'sale', 'id': id, 'code': '5-000002', 'status': 'returned', 'mine': false, 'here': false, 'branch': 'Loja Norte',
            'document': {'model': '65', 'series': 1, 'number': 9, 'access_key': '3526', 'status': 'authorized', 'protocol': '1352'},
            'items': const [], 'payments': const [], 'returns': const [],
          },
          fetchSalePrint: (userId, saleId, print) async {
            asked.add((saleId, print));
            if (print == 'reprint') throw const ApiException('FA345');
            return {
              'sale_code': '5-000002', 'company': {'trade_name': 'Farmácia Demonstração'}, 'branch': {'name': 'Loja Norte'},
              'terminal': {'number': 5}, 'seller': {'code': 3, 'name': 'Operador Centro'}, 'invoice_document': null,
              'items': [{'line': 1, 'product_id': 'x', 'product_name': 'Dipirona', 'quantity': 2, 'scan_code': '7890000000017'}],
            };
          },
        );
      });
      await tester.binding.setSurfaceSize(const Size(1600, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: SaleSearchDialog(controller: controller))));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(searched.single.containsKey('allBranches'), isFalse);
      await tester.tap(find.byKey(const Key('sales-all-branches')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('sales-search')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(searched.last, containsPair('allBranches', '1'));
      expect(find.text(caps('Loja Norte · Caixa 5')), findsOneWidget);
      await tester.tap(find.byKey(const Key('sales-row-$otherId')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      // Devolvida, com a nota autorizada: reimprime (pela central) e tem o cupom de conferência.
      expect(find.byKey(const Key('sales-reprint')), findsOneWidget);
      await tester.tap(find.byKey(const Key('sales-check-coupon')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(asked.last, (otherId, 'check-coupon'));
      expect(find.byKey(const Key('sales-done')), findsOneWidget);
      expect(receiptTexts(printer.printed['5-000002-conferencia']!), contains('CUPOM DE CONFERÊNCIA'));
      // A central recusou a 2ª via: o aviso aparece na própria consulta.
      await tester.tap(find.byKey(const Key('sales-reprint')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(asked.last, (otherId, 'reprint'));
      expect(find.textContaining(caps(ErrorDisplay.fromCode('FA345').message)), findsOneWidget);
    });

    testWidgets('barra: botão Vendas só com a permissão, apagado sem internet', (tester) async {
      await tester.runAsync(() => setUpPos(searchSales: (userId, filter) async => const {}));
      await tester.binding.setSurfaceSize(const Size(1600, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await openMenuOf(tester, 'sales-open');
      expect(find.byKey(const Key('sales-open')), findsNothing);
      await tester.runAsync(() => setUpPos(
        operatorPermissions: const ['sales.sell', 'pdv.sales_search'],
        searchSales: (userId, filter) async => const {},
      ));
      await tester.pumpWidget(MaterialApp(home: PosScreen(key: UniqueKey(), controller: controller, online: false)));
      await openMenuOf(tester, 'sales-open');
      expect(menuItem(tester, 'sales-open').onPressed, isNull);
      await tester.pumpWidget(MaterialApp(home: PosScreen(key: UniqueKey(), controller: controller)));
      await openMenuOf(tester, 'sales-open');
      expect(menuItem(tester, 'sales-open').onPressed, isNotNull);
    });

    testWidgets('menu Atendimento: as telas que abrem por tecla, com a tecla ao lado; a versão no Sistema', (tester) async {
      await tester.runAsync(() => setUpPos(searchSales: (userId, filter) async => const {}));
      await tester.binding.setSurfaceSize(const Size(1600, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller, appVersion: '0.2.170')));
      await openMenuOf(tester, 'menu-customer');
      for (final (key, shortcut) in [('menu-credit-receipt', 'F11'), ('menu-invoice-document', 'F1')]) {
        expect(find.descendant(of: find.byKey(Key(key)), matching: find.textContaining(shortcut)), findsOneWidget, reason: key);
      }
      // Sem a busca de clientes no terminal, a opção do cliente não aparece; nota da venda só com itens.
      expect(find.byKey(const Key('menu-customer')), findsNothing);
      expect(menuItem(tester, 'menu-invoice-document').onPressed, isNull);
      // Receber crediário abre a mesma tela do F11.
      await tester.tap(find.byKey(const Key('menu-credit-receipt')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('credit-receipt-dialog')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await openMenuOf(tester, 'version-info');
      expect(find.descendant(of: find.byKey(const Key('version-info')), matching: find.textContaining('0.2.170')), findsOneWidget);
    });
  });

  test('mensagem do cancelamento: sempre lembra da devolução; venda mantida pede a devolução', () {
    for (final refund in ['same_session', 'open_session', 'no_session', 'none']) {
      expect(PosController.cancelMessage('C1-5', {'cash_refund': refund}), allOf(startsWith('Venda C1-5 cancelada.'), endsWith('Cartão ou PIX: estorne na maquininha ou pelo banco.')));
    }
    expect(PosController.cancelMessage('C1-5', {'cash_refund': 'none'}), contains('Devolva ao cliente o que foi pago'));
    expect(PosController.cancelMessage('C1-5', {'cash_refund': 'none', 'sale_kept': 'late'}), contains('acerte pela devolução'));
    expect(PosController.cancelMessage('C1-5', {'already': true}), startsWith('A venda C1-5 já estava cancelada'));
  });

  test('sem o pedido à central (sem internet configurada) ou depois de 30 minutos, não oferece cancelar', () async {
    await setUpPos();
    await sell('7890000000017');
    expect(controller.cancelableNfce, isNull);
  });

  test('alerta da contingência: aviso na metade do prazo da filial, vencido no prazo', () async {
    await setUpPos();
    expect(nfceContingencyAlert(database, DateTime.now(), limit: contingencyLimitOf(database)), isNull);
    await sellWith(controller, database, FakeTransport(() => throw const SocketException('sem rede')), '7890000000017');
    final emitted = database.nfceContingency().oldest!;
    final limit = contingencyLimitOf(database);
    expect(limit, const Duration(hours: 24));
    final fresh = nfceContingencyAlert(database, emitted.add(const Duration(hours: 1)), limit: limit)!;
    expect([fresh.count, fresh.warning, fresh.overdue], [1, false, false]);
    expect(fresh.text, 'NFC-e em contingência: 1 (a mais antiga há 1 h)');
    final half = nfceContingencyAlert(database, emitted.add(const Duration(hours: 12)), limit: limit)!;
    expect([half.warning, half.overdue], [true, false]);
    final late = nfceContingencyAlert(database, emitted.add(const Duration(hours: 25)), limit: limit)!;
    expect([late.warning, late.overdue], [true, true]);
    expect(late.text, contains('prazo vencido'));
  });

  test('sem certificado no caixa ou produto sem tributação: venda concluída sem nota (FA738, FA723)', () async {
    await setUpPos(withCredentials: false);
    final saleId = await sell('7890000000017');
    expect(noticeCode(), 'FA738');
    expect(database.nfceOfSale(saleId), isNull);
    expect(transport.calls, isEmpty);
    expect(pendingOf(saleId), {'sale_id': saleId, 'code': 'FA738'});

    await setUpPos();
    final other = await sell('7890000000024');
    expect(noticeCode(), 'FA723');
    expect(database.nfceOfSale(other), isNull);
    // O motivo sobe com o detalhe (o produto, nada de dado pessoal); a nota autorizada não manda motivo.
    expect(pendingOf(other), {'sale_id': other, 'code': 'FA723', 'detail': 'Produto 2 sem tributação.'});
    expect(transport.calls, isEmpty);
    // O número não foi gasto.
    expect(database.nextNfceNumber(), (series: 1, number: 42));
  });

  test('serviço fica fora da NFC-e: a nota leva só a mercadoria e o pagamento sem o serviço; o cupom mostra à parte', () async {
    await setUpPos();
    controller.scan('7890000000017');
    controller.scan('7890000000031');
    expect(controller.cart.totalCents, 1790);
    // Serviço sem estoque não pede liberação de estoque negativo.
    expect(controller.pendingZeroStock, isNull);
    controller.startPayment();
    controller.addPayment(Payment(method: PaymentMethod.creditCard, amountCents: 1000));
    controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: 2000));
    await controller.finish();
    expect(noticeCode(), isNull);
    final sent = transport.calls.single.$2;
    expect(sent, contains('<vNF>12.90</vNF>'));
    expect(sent, isNot(contains('Taxa de entrega')));
    // R$ 5 do serviço saem do último pagamento (dinheiro): cartão 10, dinheiro 15, troco 12,10.
    expect(sent, contains('<tPag>03</tPag><vPag>10.00</vPag>'));
    expect(sent, contains('<tPag>01</tPag><vPag>15.00</vPag>'));
    expect(sent, contains('<vTroco>12.10</vTroco>'));
    final sale = database.nextOutboxBatch().where((item) => item.kind == 'sale').last.payload;
    expect(sale['total'], 17.9);
    final receipt = receiptTexts(controller.lastSale!.lines);
    expect(receipt, containsAll(['DANFE NFC-e - Documento Auxiliar da', 'Serviços (fora da nota fiscal):']));
    expect(receipt.any((text) => text.contains('Total da nota fiscal') && text.contains('12,90')), isTrue);
    expect(receipt.any((text) => text.contains('Taxa de entrega')), isTrue);
  });

  test('IBS/CBS ligado na empresa: o item e o total levam o grupo; produto sem o IBS/CBS no Catálogo fica com a nota pendente', () async {
    await setUpPos(ibsCbs: true, regime: 3);
    await sell('7890000000017');
    expect(noticeCode(), isNull);
    final sent = transport.calls.single.$2;
    expect(sent, contains('<IBSCBS><CST>000</CST><cClassTrib>000001</cClassTrib><gIBSCBS><vBC>12.90</vBC>'));
    expect(sent, contains('<gCBS><pCBS>0.9000</pCBS><vCBS>0.12</vCBS></gCBS>'));
    expect(sent, contains('<IBSCBSTot><vBCIBSCBS>12.90</vBCIBSCBS>'));
    final other = await sell('7890000000055');
    expect(noticeCode(), 'FA723');
    expect(pendingOf(other), {'sale_id': other, 'code': 'FA723', 'detail': 'Produto sem CST ou cClassTrib do IBS/CBS (item 5).'});
  });

  test('responsável técnico da central: a nota leva o infRespTec; sem cadastro, não leva', () async {
    await setUpPos(responsible: {'cnpj': '11222333000181', 'contact': 'Equipe Suri', 'email': 'suporte@exemplo.com.br', 'phone': '4133334444'});
    await sell('7890000000017');
    expect(noticeCode(), isNull);
    // A entrega de teste não tem CSRT: só a identificação (UF sem CSRT).
    expect(transport.calls.single.$2, contains(
      '<infRespTec><CNPJ>11222333000181</CNPJ><xContato>Equipe Suri</xContato><email>suporte@exemplo.com.br</email>'
      '<fone>4133334444</fone></infRespTec></infNFe>',
    ));
  });

  test('Simples Nacional com o IBS/CBS ligado: em 2026 a nota sai sem o grupo (NT 2025.002)', () async {
    await setUpPos(ibsCbs: true);
    await sell('7890000000055');
    expect(noticeCode(), isNull);
    expect(transport.calls.single.$2, isNot(contains('IBSCBS')));
  });

  test('IBS/CBS desligado: a nota sai sem o grupo', () async {
    await setUpPos();
    await sell('7890000000017');
    expect(transport.calls.single.$2, isNot(contains('IBSCBS')));
    expect(transport.calls.single.$2, isNot(contains('infRespTec')));
  });

  test('pedido de reenvio da retaguarda: a recusada é refeita com o mesmo número; sem tributação volta com o motivo', () async {
    await setUpPos();
    sefazReply = () => response(status: '1115', reason: 'IBS/CBS nao informado. [nItem:1]');
    final rejected = await sell('7890000000017');
    expect(noticeCode(), 'FA736');
    final before = database.nfceOfSale(rejected)!;
    expect([before.status, before.number], ['rejected', 42]);
    final untaxed = await sell('7890000000024');
    expect(database.nfceOfSale(untaxed), isNull);

    // O pedido desce nos dados fiscais (com um de venda que não é deste caixa).
    database.applyPage(
      PullPage(format: 8, until: '11', items: [
        PullItem(type: 'fiscal', id: branchId, data: {
          ...database.fiscal!,
          'nfce_requests': [
            {'id': 'r1', 'sale_id': rejected, 'requested_at': '2026-11-30T20:00:00Z'},
            {'id': 'r2', 'sale_id': untaxed, 'requested_at': '2026-11-30T20:00:01Z'},
            {'id': 'r3', 'sale_id': '019a0000-0000-7000-8000-0000000000aa', 'requested_at': '2026-11-30T20:00:02Z'},
          ],
        }),
      ]),
      now: DateTime(2026, 11, 26, 12, 30),
    );
    final emitter = controller.nfce!;
    final processor = NfceResendProcessor(
      database: database,
      emitter: emitter,
      retransmitter: NfceRetransmitter(
        database: database, credentials: emitter.credentials, sefaz: SefazClient(transport: transport), terminalId: emitter.terminalId,
      ),
    );
    sefazReply = () => response();
    expect(await processor.tick(), 3);
    final after = database.nfceOfSale(rejected)!;
    expect([after.id, after.number, after.status], [before.id, 42, 'authorized']);
    final results = {
      for (final item in database.nextOutboxBatch().where((item) => item.kind == 'nfce_resend_result'))
        item.payload['request_id']: item.payload,
    };
    expect(results['r1'], {'request_id': 'r1', 'status': 'done'});
    expect(results['r2'], {'request_id': 'r2', 'status': 'failed', 'code': 'FA723', 'detail': 'Produto 2 sem tributação.'});
    expect(results['r3'], {'request_id': 'r3', 'status': 'failed', 'code': 'FA698'});
    // A nota refeita sobe de novo, autorizada, com o mesmo id.
    expect(database.nextOutboxBatch().where((item) => item.kind == 'nfce' && item.payload['id'] == before.id).last.payload['status'], 'authorized');
    // Atendidos: não atende de novo enquanto a central ainda manda o pedido.
    expect(await processor.tick(), 0);
  });

  test('NFC-e desligada na filial: a venda conclui sem aviso e sobe com o motivo FA730', () async {
    await setUpPos(enabled: false, withCredentials: false);
    final saleId = await sell('7890000000017');
    expect(noticeCode(), isNull);
    expect(transport.calls, isEmpty);
    expect(pendingOf(saleId), {'sale_id': saleId, 'code': 'FA730'});
  });

  test('homologação com a NFC-e desligada: nota simulada na série 999, sem Sefaz; a série real não anda', () async {
    await setUpPos(enabled: false, withCredentials: false, simulate: true);
    final first = await sell('7890000000017');
    final second = await sell('7890000000017');
    expect(noticeCode(), isNull);
    expect(transport.calls, isEmpty);
    expect(pendingOf(first), isNull);
    final nfce = database.nfceOfSale(first)!;
    expect([nfce.series, nfce.number, nfce.status, nfce.environment, nfce.simulated], [999, 1000001, 'authorized', 2, true]);
    expect(database.nfceOfSale(second)!.number, 1000002);
    expect(nfce.protocol, matches(RegExp(r'^999\d{12}$')));
    expect(nfce.accessKey.substring(22, 25), '999');
    // XML com o protocolo fictício, sem assinatura.
    expect(nfce.xml, contains('<nProt>${nfce.protocol}</nProt><cStat>100</cStat>'));
    expect(nfce.xml, contains('SIMULADA'));
    expect(nfce.xml, isNot(contains('Signature')));
    expect(nfce.xml, contains('<tpAmb>2</tpAmb>'));
    // Sobe marcada; a série de verdade continua no 42.
    final payload = database.nextOutboxBatch().where((item) => item.kind == 'nfce' && item.payload['sale_id'] == first).single.payload;
    expect([payload['simulated'], payload['series']], [true, 999]);
    expect(database.nextNfceNumber(), (series: 1, number: 42));
    // O cupom avisa.
    expect(receiptTexts(nfceReceiptLines(nfce)), contains('NOTA SIMULADA, NÃO ENVIADA À SEFAZ'));
  });

  test('a simulada só vale com a NFC-e desligada; ligada, a nota vai à Sefaz como sempre', () async {
    await setUpPos(simulate: true);
    final saleId = await sell('7890000000017');
    final nfce = database.nfceOfSale(saleId)!;
    expect([nfce.series, nfce.simulated], [1, false]);
    expect(transport.calls, hasLength(1));
  });

  test('pedido de reenvio da venda sem nota (FA730): no caixa de homologação sai a simulada', () async {
    await setUpPos(enabled: false, withCredentials: false);
    final saleId = await sell('7890000000017');
    expect(pendingOf(saleId), {'sale_id': saleId, 'code': 'FA730'});
    final old = controller.nfce!;
    final emitter = NfceEmitter(
      database: database, credentials: old.credentials, sefaz: SefazClient(transport: transport), terminalId: old.terminalId,
      appVersion: '0.2.4', simulate: true,
    );
    database.applyPage(
      PullPage(format: 8, until: '11', items: [
        PullItem(type: 'fiscal', id: branchId, data: {
          ...database.fiscal!,
          'nfce_requests': [{'id': 'r1', 'sale_id': saleId, 'requested_at': '2026-11-30T20:00:00Z'}],
        }),
      ]),
      now: DateTime(2026, 11, 26, 12, 30),
    );
    final processor = NfceResendProcessor(
      database: database,
      emitter: emitter,
      retransmitter: NfceRetransmitter(
        database: database, credentials: emitter.credentials, sefaz: SefazClient(transport: transport), terminalId: emitter.terminalId,
      ),
    );
    expect(await processor.tick(), 1);
    expect(database.nfceOfSale(saleId)!.simulated, isTrue);
    expect(transport.calls, isEmpty);
    expect(database.nextOutboxBatch().where((item) => item.kind == 'nfce_resend_result').single.payload, {'request_id': 'r1', 'status': 'done'});
  });

  test('venda só de serviço não tem nota; brinde não entra na venda (FA694)', () async {
    await setUpPos();
    controller.scan('7890000000048');
    expect(noticeCode(), 'FA694');
    expect(controller.cart.isEmpty, isTrue);
    final saleId = await sell('7890000000031');
    expect(noticeCode(), isNull);
    expect(database.nfceOfSale(saleId), isNull);
    expect(transport.calls, isEmpty);
    expect(controller.lastSale!.lines.map((line) => line.text), contains('COMPROVANTE DE VENDA - NÃO É DOCUMENTO FISCAL'));
    expect(database.nextNfceNumber(), (series: 1, number: 42));
    expect(pendingOf(saleId)?['code'], 'FA695');
  });

  test('a nota da venda em contingência passa no schema oficial da NF-e', () async {
    await setUpPos();
    final saleId = await sellWith(controller, database, FakeTransport(() => throw const SocketException('sem rede')), '7890000000017');
    final file = File('${Directory.systemTemp.createTempSync('nfce-venda').path}/nota.xml')
      ..writeAsStringSync(database.nfceOfSale(saleId)!.xml);
    try {
      final result = await Process.run(Platform.isWindows ? 'powershell' : 'pwsh', [
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'tool/validate-xsd.ps1',
        '-Schema', 'test/fixtures/schemas/PL_010h_v1.03/nfe_v4.00.xsd', '-Xml', file.path,
      ]);
      expect('${result.stdout}${result.stderr}'.trim(), 'valido');
    } on ProcessException {
      markTestSkipped('PowerShell indisponível: validação de schema não rodou.');
    }
  });
}

String _moment(DateTime value) {
  String two(int v) => v.toString().padLeft(2, '0');
  final local = value.toLocal();
  return '${two(local.day)}/${two(local.month)}/${local.year} ${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

/// Venda com outra resposta da Sefaz (troca o emissor do caixa pelo mesmo, com o transporte dado).
Future<String> sellWith(PosController controller, LocalDatabase database, FakeTransport transport, String barcode) async {
  final emitter = controller.nfce!;
  final replaced = PosController(
    nfce: NfceEmitter(
      database: database,
      credentials: emitter.credentials,
      sefaz: SefazClient(transport: transport),
      terminalId: emitter.terminalId,
      appVersion: emitter.appVersion,
    ),
    database: database,
    auth: PosAuth(database: database),
    printer: () => FakePrinter(),
    terminalNumber: () => 1,
  );
  await replaced.login('3', '2468');
  replaced.scan(barcode);
  replaced.startPayment();
  replaced.addPayment(Payment(method: PaymentMethod.cash, amountCents: 2000));
  await replaced.finish();
  controller.notice = replaced.notice;
  controller.info = replaced.info;
  controller.lastSale = replaced.lastSale;
  return database.nextOutboxBatch().where((item) => item.kind == 'sale').last.payload['id']! as String;
}

/// Sefaz falsa que responde conforme o endereço (consulta ou autorização) e o corpo (a chave).
class RoutingTransport implements SefazTransport {
  RoutingTransport(this.reply);

  final String Function(Uri url, String body) reply;
  final calls = <(Uri, String)>[];

  @override
  Future<String> post(Uri url, String body, {required NfceCredentials credentials, required Duration timeout}) async {
    calls.add((url, body));
    return reply(url, body);
  }
}

/// Resposta da consulta pela chave (retConsSitNFe), com o protocolo quando autorizada.
String consultResponse(String status) {
  final protocol = status == '100'
      ? '<protNFe versao="4.00"><infProt><tpAmb>2</tpAmb><dhRecbto>2026-11-26T15:00:01-03:00</dhRecbto>'
          '<nProt>135260000000777</nProt><cStat>100</cStat><xMotivo>Autorizado o uso da NF-e</xMotivo></infProt></protNFe>'
      : '';
  return '<?xml version="1.0" encoding="utf-8"?><soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope"><soap:Body>'
      '<nfeResultMsg><retConsSitNFe xmlns="http://www.portalfiscal.inf.br/nfe" versao="4.00"><tpAmb>2</tpAmb>'
      '<cStat>$status</cStat><xMotivo>Motivo $status</xMotivo>$protocol</retConsSitNFe></nfeResultMsg></soap:Body></soap:Envelope>';
}
