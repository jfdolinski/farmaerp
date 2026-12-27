import 'package:uuid/uuid.dart';
import '../core/document.dart';

import '../core/local_logger.dart';
import '../core/server_clock.dart';
import '../local/local_database.dart';
import '../pos/cart.dart';
import 'access_key.dart';
import 'nfce.dart';
import 'nfce_credentials.dart';
import 'nfce_simulation.dart';
import 'sefaz.dart';
import 'xml_signer.dart';

/// Resultado da emissão para o caixa: a nota (quando chegou a ser montada) e o aviso ao operador.
class NfceOutcome {
  const NfceOutcome({this.nfce, this.noticeCode, this.detail});

  /// Nota montada e assinada: autorizada, recusada ou pendente (sem resposta da Sefaz).
  final LocalNfce? nfce;

  /// Aviso quando a nota não saiu autorizada: FA736 recusada, FA739 em contingência, FA737 sem
  /// resposta e sem contingência, FA738 sem certificado, FA723 a FA726 dados fiscais. A venda é concluída mesmo assim (nota pendente).
  final String? noticeCode;

  /// Motivo técnico, só para o log.
  final String? detail;

  bool get authorized => nfce?.authorized ?? false;
}

/// Resultado da NF-e de venda (modelo 55), emitida antes de a venda ser gravada. [blockCode]: a venda
/// não pode ser concluída com NF-e (sem comunicação com a Sefaz, recusa, dados que faltam); nada foi
/// gasto e o operador tenta de novo ou troca para NFC-e. Sem ele, a nota volta autorizada ou pendente
/// (enviada sem resposta: o caixa consulta depois) e a venda segue.
class NfeOutcome {
  const NfeOutcome({this.nfe, this.blockCode, this.noticeCode, this.detail});

  final LocalNfce? nfe;
  final String? blockCode;
  final String? noticeCode;

  /// Motivo (da Sefaz ou técnico): o da recusa aparece para o operador; o resto vai só para o log.
  final String? detail;

  bool get blocked => blockCode != null;
}

/// Cliente da venda pronto para ser o destinatário da NF-e: pessoa jurídica com CNPJ e endereço
/// completo, com o código do município. Null quando falta algum dado (a NF-e não é oferecida).
NfeRecipient? nfeRecipientOf(Map<String, Object?>? customer) {
  if (customer == null || customer['person_type'] != 'company') return null;
  String? text(String key) {
    final value = (customer[key] as String?)?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  final document = text('document');
  final street = text('street'), number = text('street_number'), district = text('district');
  final cityCode = text('city_code'), city = text('city'), uf = text('state'), postal = text('postal_code');
  if (document == null || document.length != 14 || street == null || number == null || district == null ||
      cityCode == null || city == null || uf == null || postal == null) {
    return null;
  }
  final registration = text('state_registration');
  final indicator = (customer['ie_indicator'] as int?) ??
      (registration != null && RegExp(r'^\d+$').hasMatch(registration) ? 1 : registration == 'ISENTO' ? 2 : 9);
  return NfeRecipient(
    cnpj: document,
    name: text('name') ?? '',
    ieIndicator: indicator,
    stateRegistration: indicator == 1 ? registration : null,
    street: street,
    number: number,
    complement: text('complement'),
    district: district,
    cityCode: cityCode,
    city: city,
    uf: uf,
    postalCode: postal,
    phone: text('phone'),
    email: text('email'),
  );
}

/// Forma de pagamento da venda para o tPag da NFC-e.
NfcePayment nfcePayment(Payment payment) => switch (payment.method) {
  PaymentMethod.cash => NfcePayment(type: '01', cents: payment.amountCents),
  PaymentMethod.creditCard => NfcePayment(type: '03', cents: payment.amountCents),
  PaymentMethod.debitCard => NfcePayment(type: '04', cents: payment.amountCents),
  PaymentMethod.pix => NfcePayment(type: '17', cents: payment.amountCents),
  // Crediário, convênio e crédito de devolução: crédito na própria loja.
  PaymentMethod.storeCredit || PaymentMethod.agreement || PaymentMethod.returnCredit =>
    NfcePayment(type: '05', cents: payment.amountCents),
  PaymentMethod.cashback => NfcePayment(type: '99', cents: payment.amountCents, description: 'Cashback'),
};

/// Pagamentos que vão na nota. Os serviços ficam fora dela (a NFC-e e a NF-e são de mercadoria): o
/// valor deles sai dos pagamentos a partir do último, e o troco fica como foi.
List<NfcePayment> fiscalPayments(Cart cart) {
  var left = cart.lines.where((line) => line.product.isService).fold(0, (sum, line) => sum + line.totalCents);
  final amounts = [for (final payment in cart.payments) payment.amountCents];
  for (var index = amounts.length - 1; index >= 0 && left > 0; index -= 1) {
    final cut = amounts[index] < left ? amounts[index] : left;
    amounts[index] -= cut;
    left -= cut;
  }
  return [
    for (var index = 0; index < amounts.length; index += 1)
      if (amounts[index] > 0)
        switch (nfcePayment(cart.payments[index])) {
          final payment => NfcePayment(type: payment.type, cents: amounts[index], description: payment.description),
        },
  ];
}

/// Grupo IBS/CBS da reforma tributária ligado na empresa (a central manda nos dados fiscais).
/// Responsável técnico da nota: os dados públicos descem com a filial; o CSRT da UF, no envelope.
TechnicalResponsible? technicalResponsibleOf(Map<String, dynamic>? fiscal, NfceCredentials credentials) =>
    TechnicalResponsible.fromJson((fiscal?['nfce'] as Map?)?['technical_responsible'], csrtId: credentials.csrtId, csrt: credentials.csrt);

bool ibsCbsEnabled(Map<String, dynamic>? fiscal) => (fiscal?['company'] as Map?)?['ibs_cbs'] == true;

/// Carrinho da venda já gravada, para montar a nota de novo (pedido de reenvio): os itens com o preço
/// e o desconto da venda, os pagamentos e o cliente. Null se a venda não é deste caixa ou um produto
/// saiu do cadastro.
Cart? cartForSale(LocalDatabase database, String saleId) {
  final sale = database.saleForNote(saleId);
  if (sale == null) return null;
  final cart = Cart()..fiscalModel = sale.fiscalModel;
  for (final item in sale.items) {
    final product = database.saleProductById(item.productId);
    if (product == null) return null;
    cart.lines.add(CartLine(product: product.withPrice(item.unitPriceCents), quantityMilli: item.quantityMilli, unitPriceCents: item.unitPriceCents)
      ..manualDiscountCents = item.discountCents);
  }
  for (final payment in sale.payments) {
    final method = PaymentMethod.values.where((m) => m.code == payment.method).firstOrNull;
    if (method == null) return null;
    cart.payments.add(Payment(
      method: method, amountCents: payment.amountCents, cardBrand: payment.cardBrand, authorizationCode: payment.authorizationCode,
    ));
  }
  final customer = sale.customerId;
  if (customer != null) cart.customer = SaleCustomer(id: customer, name: '', code: 0);
  // Venda de antes do CPF na nota: vale o CPF do cliente identificado, como era.
  // Vazio: a venda foi sem documento na nota.
  cart.invoiceDocument = switch (sale.invoiceDocument) {
    null => customer == null ? null : customerInvoiceDocument(database, customer, cpfOnly: true),
    '' => null,
    final document => document,
  };
  return cart;
}

/// CPF (ou CNPJ) do cadastro do cliente, para já vir na nota. [cpfOnly]: só pessoa física.
String? customerInvoiceDocument(LocalDatabase database, String customerId, {bool cpfOnly = false}) {
  final document = database.customerById(customerId)?['document'] as String?;
  if (document == null) return null;
  if (document.length == 11 && isValidCpf(document)) return document;
  return !cpfOnly && document.length == 14 && isValidCnpj(document) ? document : null;
}

/// A venda tem mercadoria para a nota? Só serviços: não há nota.
bool hasFiscalItems(Cart cart) => cart.lines.any((line) => !line.product.isService);

/// Motivo da contingência SVC da NF-e 55 (xJust, 15 a 256 caracteres).
const nfeContingencyReason = 'Sefaz da UF sem comunicacao no momento da emissao';

/// Motivo da contingência que vai na nota (xJust, 15 a 256 caracteres).
const contingencyReason = 'Sem comunicacao com a Sefaz no momento da venda';

/// Emite a NFC-e da venda no caixa, direto na Sefaz da UF. Sem resposta da Sefaz, a nota sai em
/// contingência offline (tpEmis 9), com o mesmo número, e é transmitida depois. Nunca impede a
/// venda: o que der errado vira aviso.
class NfceEmitter {
  NfceEmitter({
    required this.database,
    required this.credentials,
    required this.sefaz,
    required this.terminalId,
    required this.appVersion,
    this.logger,
    this.simulate = false,
    DateTime Function()? clock,
  }) : _clock = clock ?? pdvNow;

  final LocalDatabase database;
  final NfceCredentialService credentials;
  final SefazClient sefaz;
  final String? Function() terminalId;
  final String appVersion;
  final LocalLogger? logger;

  /// Caixa de homologação: com a NFC-e desligada na filial, a venda sai com a nota simulada.
  final bool simulate;
  final DateTime Function() _clock;

  /// A filial emite NFC-e neste caixa.
  bool get enabled => credentials.enabled;

  /// A venda sem nota sai com a simulada (homologação e NFC-e desligada).
  bool get simulating => simulate && !enabled;

  /// [reuse]: a nota recusada desta venda, refeita com o mesmo id, série e número (pedido de reenvio).
  Future<NfceOutcome?> emit({required String saleId, required Cart cart, LocalNfce? reuse}) async {
    if (!hasFiscalItems(cart)) return null;
    if (!enabled) return simulating && reuse == null ? _simulated(saleId, cart) : null;
    final now = _clock();
    final terminal = terminalId();
    final opened = terminal == null ? null : await _credentials(terminal);
    if (opened == null) return const NfceOutcome(noticeCode: 'FA738');
    NfceDocument build({required ({int series, int number}) numbering, int emissionType = 1}) {
      final issuer = NfceIssuer.fromFiscal(database.fiscal!);
      return buildNfce(
        NfceInput(
          issuer: issuer,
          ibsCbs: ibsCbsEnabled(database.fiscal),
          items: [for (final line in cart.lines) if (!line.product.isService) _item(line, now)],
          payments: fiscalPayments(cart),
          changeCents: cart.changeCents,
          series: numbering.series,
          number: numbering.number,
          emittedAt: now,
          environment: credentials.environment,
          emissionType: emissionType,
          contingencyAt: emissionType == 9 ? now : null,
          contingencyReason: emissionType == 9 ? contingencyReason : null,
          numericCode: randomNumericCode(numbering.number),
          appVersion: appVersion,
          customerDocument: cart.invoiceDocument,
          csc: Csc(id: opened.cscId, token: opened.csc),
          technicalResponsible: technicalResponsibleOf(database.fiscal, opened),
        ),
        SigningCredential.fromPem(privateKeyPem: opened.privateKeyPem, certificatePem: opened.certificatePem),
      );
    }

    late NfceDocument document;
    late final ({int series, int number}) numbering;
    try {
      if (database.fiscal == null) throw const FiscalException('FA724', 'Sem dados fiscais da filial.');
      final next = reuse == null ? database.nextNfceNumber() : (series: reuse.series, number: reuse.number);
      if (next == null) throw const FiscalException('FA724', 'Caixa sem série do modelo 65.');
      numbering = next;
      document = build(numbering: next);
    } on FiscalException catch (error) {
      logger?.warn('NFC-e não montada', fields: {'error_code': error.code, 'err': error.detail});
      return NfceOutcome(noticeCode: error.code, detail: error.detail);
    }

    final result = await sefaz.authorize(
      signedNfe: document.xml,
      uf: (database.fiscal!['branch'] as Map)['state'] as String,
      environment: credentials.environment,
      credentials: opened,
    );
    LocalNfce nfce({required String status, String? protocol, String? statusCode, String? reason, String? xml, DateTime? authorizedAt, int emissionType = 1}) =>
        LocalNfce(
          id: reuse?.id ?? const Uuid().v7(),
          saleId: saleId,
          series: numbering.series,
          number: numbering.number,
          accessKey: document.accessKey,
          environment: credentials.environment,
          emissionType: emissionType,
          status: status,
          protocol: protocol,
          statusCode: statusCode,
          reason: reason,
          xml: xml ?? document.xml,
          qrCode: document.qrCode,
          consultUrl: document.consultUrl,
          emittedAt: now,
          authorizedAt: authorizedAt,
        );
    // Só a chave e a situação no log: nada de dados do cliente.
    switch (result) {
      case SefazAuthorized():
        logger?.info('NFC-e autorizada', fields: {'number': numbering.number, 'series': numbering.series, 'status_code': result.statusCode});
        return NfceOutcome(
          nfce: nfce(
            status: 'authorized',
            protocol: result.protocol,
            statusCode: result.statusCode,
            reason: result.reason,
            xml: result.procXml,
            authorizedAt: result.authorizedAt,
          ),
        );
      case SefazRejected():
        logger?.warn('NFC-e recusada pela Sefaz', fields: {'number': numbering.number, 'status_code': result.statusCode});
        return NfceOutcome(
          nfce: nfce(status: 'rejected', statusCode: result.statusCode, reason: result.reason),
          noticeCode: 'FA736',
          detail: '${result.statusCode} ${result.reason}',
        );
      case SefazDuplicate() || SefazCanceled() || SefazNotFound():
        // A Sefaz já tem esta nota (a resposta de antes se perdeu): fica pendente com a mesma chave
        // e a retransmissão consulta e pega o protocolo. (Cancelada e "não consta" só vêm da consulta.)
        logger?.warn('NFC-e já recebida pela Sefaz; consultar depois', fields: {'number': numbering.number});
        return NfceOutcome(nfce: nfce(status: 'pending', reason: 'A Sefaz já recebeu esta nota; falta o protocolo.'));
      case SefazUnavailable():
        // Contingência offline: a mesma numeração, outra chave (tpEmis 9) e o QR Code com o digest.
        logger?.warn('NFC-e em contingência', fields: {'number': numbering.number, 'err': result.reason});
        try {
          document = build(numbering: numbering, emissionType: 9);
        } on FiscalException catch (error) {
          return NfceOutcome(nfce: nfce(status: 'pending', reason: result.reason), noticeCode: 'FA737', detail: error.detail);
        }
        return NfceOutcome(
          nfce: nfce(status: 'contingency', reason: result.reason, emissionType: 9),
          noticeCode: 'FA739',
          detail: result.reason,
        );
    }
  }

  /// NF-e de venda (modelo 55) para cliente PJ, com DANFE A4. Emitida antes de gravar a venda: sem
  /// comunicação com a Sefaz (o pedido nem saiu) ou recusada, a venda não é concluída com NF-e e o
  /// número não é gasto. Enviada e sem resposta, fica pendente com o mesmo número: o caixa consulta
  /// depois. Sem contingência por enquanto.
  Future<NfeOutcome> emitNfe({required String saleId, required Cart cart}) async {
    final now = _clock();
    final terminal = terminalId();
    final opened = terminal == null || !enabled ? null : await _credentials(terminal);
    if (opened == null) return const NfeOutcome(blockCode: 'FA738');
    final customer = cart.customer;
    final recipient = nfeRecipientOf(customer == null ? null : database.customerById(customer.id));
    if (recipient == null) return const NfeOutcome(blockCode: 'FA784');

    final uf = (database.fiscal?['branch'] as Map?)?['state'] as String?;
    late final ({int series, int number}) numbering;
    late final String numericCode;
    late final List<NfceItem> items;
    NfeDocument build(int emissionType) => buildNfe(
      NfeInput(
        issuer: NfceIssuer.fromFiscal(database.fiscal!),
        ibsCbs: ibsCbsEnabled(database.fiscal),
        recipient: recipient,
        items: items,
        payments: fiscalPayments(cart),
        series: numbering.series,
        number: numbering.number,
        emittedAt: now,
        environment: credentials.environment,
        numericCode: numericCode,
        appVersion: appVersion,
        operation: 'VENDA',
        emissionType: emissionType,
        contingencyAt: emissionType == 1 ? null : now,
        contingencyReason: emissionType == 1 ? null : nfeContingencyReason,
        technicalResponsible: technicalResponsibleOf(database.fiscal, opened),
      ),
      SigningCredential.fromPem(privateKeyPem: opened.privateKeyPem, certificatePem: opened.certificatePem),
    );
    var document = NfeDocument(accessKey: '', xml: '', totalCents: 0);
    try {
      if (database.fiscal == null || uf == null) throw const FiscalException('FA724', 'Sem dados fiscais da filial.');
      final next = database.nextFiscalNumber('55');
      if (next == null) throw const FiscalException('FA724', 'Caixa sem série do modelo 55.');
      numbering = next;
      numericCode = randomNumericCode(next.number);
      if (!hasFiscalItems(cart)) throw const FiscalException('FA726', 'Venda só de serviços: sem NF-e.');
      items = [for (final line in cart.lines) if (!line.product.isService) _item(line, now)];
      document = build(1);
    } on FiscalException catch (error) {
      logger?.warn('NF-e não montada', fields: {'error_code': error.code, 'err': error.detail});
      return NfeOutcome(blockCode: error.code, detail: error.detail);
    }

    var emissionType = 1;
    var result = await sefaz.authorize(
      signedNfe: document.xml,
      uf: uf,
      environment: credentials.environment,
      credentials: opened,
      model: '55',
    );
    // Sefaz da UF fora (não chegou ou serviço parado): a mesma nota, em contingência na Sefaz Virtual
    // (SVC), com a hora e o motivo. Se a SVC também não responder, o caixa está sem internet: bloqueia.
    if (result is SefazUnavailable && !result.sent) {
      final svc = svcEmissionType(uf);
      if (svc != null) {
        logger?.warn('NF-e em contingência SVC', fields: {'number': numbering.number, 'emission_type': svc, 'err': result.reason});
        try {
          document = build(svc);
        } on FiscalException catch (error) {
          return NfeOutcome(blockCode: error.code, detail: error.detail);
        }
        emissionType = svc;
        result = await sefaz.authorize(
          signedNfe: document.xml,
          uf: uf,
          environment: credentials.environment,
          credentials: opened,
          model: '55',
          emissionType: svc,
        );
      }
    }
    LocalNfce nfe({required String status, String? protocol, String? statusCode, String? reason, String? xml, DateTime? authorizedAt}) => LocalNfce(
      id: const Uuid().v7(),
      saleId: saleId,
      model: '55',
      series: numbering.series,
      number: numbering.number,
      accessKey: document.accessKey,
      environment: credentials.environment,
      emissionType: emissionType,
      status: status,
      protocol: protocol,
      statusCode: statusCode,
      reason: reason,
      xml: xml ?? document.xml,
      qrCode: '',
      consultUrl: '',
      emittedAt: now,
      authorizedAt: authorizedAt,
    );
    // Só o número e a situação no log: nada de dados do cliente.
    switch (result) {
      case SefazAuthorized():
        logger?.info('NF-e autorizada', fields: {
          'number': numbering.number, 'series': numbering.series, 'status_code': result.statusCode, 'emission_type': emissionType,
        });
        return NfeOutcome(
          nfe: nfe(
            status: 'authorized',
            protocol: result.protocol,
            statusCode: result.statusCode,
            reason: result.reason,
            xml: result.procXml,
            authorizedAt: result.authorizedAt,
          ),
        );
      case SefazRejected():
        logger?.warn('NF-e recusada pela Sefaz', fields: {'number': numbering.number, 'status_code': result.statusCode});
        return NfeOutcome(blockCode: 'FA782', detail: '${result.statusCode} ${result.reason}');
      case SefazUnavailable(sent: false):
        logger?.warn('NF-e sem comunicação com a Sefaz', fields: {'number': numbering.number, 'err': result.reason});
        return NfeOutcome(blockCode: 'FA781', detail: result.reason);
      case SefazUnavailable() || SefazDuplicate() || SefazCanceled() || SefazNotFound():
        // Enviada e sem resposta (ou a Sefaz já tinha a nota): fica pendente com esta chave e o caixa
        // consulta depois (na SVC, se foi para lá). A venda segue.
        logger?.warn('NF-e enviada sem resposta; consultar depois', fields: {'number': numbering.number});
        return NfeOutcome(
          nfe: nfe(status: 'pending', reason: 'Enviada à Sefaz sem resposta; o caixa consulta depois.'),
          noticeCode: 'FA785',
        );
    }
  }

  /// Nota simulada (ver nfce_simulation.dart): montada como a de verdade, sem assinatura nem Sefaz.
  NfceOutcome _simulated(String saleId, Cart cart) {
    final now = _clock();
    try {
      if (database.fiscal == null) throw const FiscalException('FA724', 'Sem dados fiscais da filial.');
      final numbering = nextSimulatedNumber(database);
      if (numbering == null) throw const FiscalException('FA724', 'Caixa sem série do modelo 65 para a nota simulada.');
      final document = buildNfce(
        NfceInput(
          issuer: NfceIssuer.fromFiscal(database.fiscal!),
          ibsCbs: ibsCbsEnabled(database.fiscal),
          items: [for (final line in cart.lines) if (!line.product.isService) _item(line, now)],
          payments: fiscalPayments(cart),
          changeCents: cart.changeCents,
          series: numbering.series,
          number: numbering.number,
          emittedAt: now,
          environment: 2,
          numericCode: randomNumericCode(numbering.number),
          appVersion: appVersion,
          customerDocument: cart.invoiceDocument,
          csc: simulatedCsc,
          technicalResponsible: TechnicalResponsible.fromJson((database.fiscal?['nfce'] as Map?)?['technical_responsible']),
        ),
        null,
      );
      final protocol = simulatedProtocol(now);
      logger?.info('NFC-e simulada (homologação, sem Sefaz)', fields: {'number': numbering.number, 'series': numbering.series});
      return NfceOutcome(
        nfce: LocalNfce(
          id: const Uuid().v7(),
          saleId: saleId,
          series: numbering.series,
          number: numbering.number,
          accessKey: document.accessKey,
          environment: 2,
          emissionType: 1,
          status: 'authorized',
          protocol: protocol,
          statusCode: '100',
          reason: simulatedReason,
          xml: simulatedProcXml(nfeXml: document.xml, accessKey: document.accessKey, protocol: protocol, at: now),
          qrCode: document.qrCode,
          consultUrl: document.consultUrl,
          emittedAt: now,
          authorizedAt: now,
        ),
      );
    } on FiscalException catch (error) {
      logger?.warn('NFC-e simulada não montada', fields: {'error_code': error.code, 'err': error.detail});
      return NfceOutcome(noticeCode: error.code, detail: error.detail);
    }
  }

  Future<NfceCredentials?> _credentials(String terminal) async {
    try {
      return await credentials.credentials(terminalId: terminal);
    } on NfceCredentialException {
      return null;
    }
  }

  NfceItem _item(CartLine line, DateTime now) {
    final data = database.nfceProductData(line.product.id, now);
    final ncm = data?.ncm;
    final tax = data?.tax;
    if (ncm == null || ncm.isEmpty) throw FiscalException('FA726', 'Produto ${line.product.code} sem NCM.');
    if (tax == null) throw FiscalException('FA723', 'Produto ${line.product.code} sem tributação.');
    return NfceItem(
      code: '${line.product.code}',
      gtin: data!.gtin,
      description: line.product.name,
      ncm: ncm,
      cest: data.cest,
      unit: data.unit,
      quantityMilli: line.quantityMilli,
      unitPriceCents: line.unitPriceCents,
      grossCents: line.grossCents,
      discountCents: line.discountCents,
      tax: tax,
    );
  }

}
