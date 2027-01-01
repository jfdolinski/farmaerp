import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:print_share/print_share.dart';
import 'package:uuid/uuid.dart';

import '../core/document.dart';
import '../core/error_display.dart';
import '../core/local_logger.dart';
import '../core/server_clock.dart';
import '../update/pdv_updater.dart';
import '../update/update_service.dart' show UpdateCheck;
import '../customers/customer_service.dart';
import '../customers/postal_service.dart';
import '../face/face_math.dart' show templateBytes;
import '../face/face_service.dart';
import '../fiscal/danfe_a4.dart';
import '../fiscal/nfce_emitter.dart';
import '../local/local_database.dart';
import '../terminal/terminal_api.dart';
import 'cart.dart';
import 'cart_snapshot.dart';
import 'cash.dart';
import 'controlled.dart';
import 'credit.dart';
import 'credit_engine.dart';
import 'credit_receipt.dart';
import 'danfe_printer.dart';
import 'pin.dart';
import 'pix.dart';
import 'discount.dart';
import 'discount_engine.dart';
import 'margin.dart';
import 'money.dart';
import 'product_images.dart';
import 'pos_auth.dart';
import 'quantity_offer.dart';
import 'receipt.dart';
import 'sale_coupon.dart';
import 'sale_dva.dart';
import 'scan_code.dart';
import 'shared_printer.dart';
import 'split_bill.dart';

/// Venda concluída, para a tela e a reimpressão.
class CompletedSale {
  const CompletedSale({
    required this.code,
    required this.totalCents,
    required this.changeCents,
    required this.lines,
    this.saleId,
    this.cashbackLines,
    this.checkCouponLines,
    this.earnedCoupons = const [],
  });

  final String code;
  /// Id da venda (para cancelar a NFC-e dela). Vazio no orçamento.
  final String? saleId;
  final int totalCents;
  final int changeCents;
  final List<ReceiptLine> lines;

  /// Cupom do cashback (o cliente ganhou ou usou), impresso à parte depois do comprovante.
  final List<ReceiptLine>? cashbackLines;

  /// Cupom de conferência, impresso depois dos outros quando a venda foi paga com uma forma que pede
  /// a impressão automática (cadastro da forma de pagamento na retaguarda).
  final List<ReceiptLine>? checkCouponLines;

  /// Cupons de desconto que o cliente ganhou com a venda, um papel para cada.
  final List<List<ReceiptLine>> earnedCoupons;

  CompletedSale withEarned(List<List<ReceiptLine>> earnedCoupons) => CompletedSale(
    code: code,
    totalCents: totalCents,
    changeCents: changeCents,
    lines: lines,
    saleId: saleId,
    cashbackLines: cashbackLines,
    checkCouponLines: checkCouponLines,
    earnedCoupons: earnedCoupons,
  );
}

/// O mesmo comprovante está parado e não pôde ser tirado da fila: não vai outro.
class StuckPrintKept implements Exception {
  const StuckPrintKept();
}

/// De qual venda é o comprovante, para o registro da impressão. Orçamento, sangria, fechamento e QR do
/// Pix não têm venda e não são registrados.
class SalePrintRef {
  const SalePrintRef(this.saleId, this.piece, {this.reprint = false});

  final String saleId;

  /// receipt (comprovante), cashback, coupon (cupom de desconto ganho) ou check (cupom de conferência).
  final String piece;
  final bool reprint;
}

/// Comprovante que a fila da impressora aceitou e não andou.
class StuckPrint {
  StuckPrint({required this.name, required this.lines, required this.job, required this.printer, this.sale});

  final String printer;
  final SalePrintRef? sale;

  final String name;
  final List<ReceiptLine> lines;
  final QueueJob job;
  QueueReason? reason;
  QueueWatch? _watch;
}

/// Produto sem estoque esperando a autorização do gerente (PDV sem internet há bastante tempo).
class PendingZeroStock {
  const PendingZeroStock({required this.product, required this.quantityMilli, this.minutesOffline, this.weighedBy});

  /// Quem confirmou o peso no autoatendimento: o registro sai quando o item entra na venda.
  final LocalUser? weighedBy;

  final SaleProduct product;
  final int quantityMilli;

  /// Minutos sem sincronizar, quando o terminal está sem internet há mais que o tempo da filial.
  final int? minutesOffline;
}

/// Produto vendido por peso, lançado e esperando o peso.
class PendingWeight {
  const PendingWeight({required this.product, this.suggestedMilli});

  final SaleProduct product;

  /// Peso que veio junto do código, para já aparecer no campo.
  final int? suggestedMilli;
}

/// Controlado da venda esperando a receita e a liberação do farmacêutico (pedidas ao finalizar).
class PendingControlled {
  const PendingControlled({required this.line});

  final CartLine line;

  SaleProduct get product => line.product;
  int get quantityMilli => line.quantityMilli;

  PrescriptionType get suggestedType => PrescriptionType.forClass(product.controlledClass!);
}

/// Ver os preços da concorrência (vindos do Catálogo) nas informações do produto.
const competitorPricesPermission = 'products.competitor_prices';

/// Quem vê o custo médio nas últimas vendas da janela do desconto (perfis em /perfis).
const viewCostPermission = 'pdv.view_cost';

/// Mudança num item da venda que tem permissão própria; o nome é a ação que a central recebe.
/// [weigh]: confirmar o peso digitado no autoatendimento.
enum ItemChange { remove, reduce, weigh }

/// Estado do caixa: quem está operando, o turno, a venda em montagem e o pagamento.
class PosController extends ChangeNotifier {
  /// Emissão da NFC-e (null: o caixa não emite, como no orçamento).
  final NfceEmitter? nfce;

  PosController({
    this.nfce,
    required this.database,
    required this.auth,
    required this.printer,
    required this.terminalNumber,
    this.onSaleSaved,
    this.onShiftClosed,
    this.customers,
    this.postal,
    this.deliveryFeeQuote,
    this.fetchDeliveries,
    this.webUrl,
    this.fetchPurchaseRequests,
    this.deliverPurchaseRequest,
    this.openBrowser,
    this.claimDelivery,
    this.correctDeliveryAddress,
    this.networkStock,
    this.competitorPrices,
    this.productSales,
    this.openQuotes,
    this.findQuote,
    this.saleForReturn,
    this.returnDocument,
    this.returnCredit,
    this.cashbackBalance,
    this.cashbackReserve,
    this.cashbackRelease,
    this.couponReserve,
    this.couponRelease,
    this.couponAward,
    this.dvaOptions,
    this.dvaReserve,
    this.dvaRelease,
    this.pbmPrograms,
    this.pbmAuthorize,
    this.pbmConfirm,
    this.pbmUndo,
    this.changePin,
    this.cancelNfce,
    this.searchSales,
    this.fetchSaleDetail,
    this.fetchSalePrint,
    this.separationCall,
    this.releaseCall,
    this.danfePrinter,
    this.syncNow,
    this.updater,
    this.logger,
    DateTime Function()? clock,
  }) : _clock = clock ?? pdvNow {
    _restoreOpenCart();
  }

  /// A venda em andamento como está guardada no banco local (para não gravar sem mudança).
  String? _savedCart;
  bool _cartReady = false;

  /// Venda (ou orçamento) em andamento que ficou guardada: fechar a janela, reiniciar ou cair a energia
  /// não perde nada. Volta como estava, com o aviso; produto que saiu do caixa fica de fora.
  void _restoreOpenCart() {
    final saved = database.openCart;
    if (saved != null) {
      try {
        final restored = restoreCartSnapshot(saved, cart, database);
        if (!cart.isEmpty || cart.customer != null) {
          paying = restored.paying;
          applyAutoDiscounts();
          info = restored.missing == 0
              ? 'Venda em andamento recuperada.'
              : 'Venda em andamento recuperada; ${restored.missing} item(ns) não estão mais neste caixa e ficaram de fora.';
          logger?.info('Venda em andamento recuperada', fields: {'items': cart.lines.length, 'missing': restored.missing});
        }
      } on Object catch (error) {
        // Guardada por uma versão que não se lê mais: o caixa segue com a tela limpa e registra.
        cart.clear();
        logger?.warn('Venda em andamento não recuperada', fields: {'err': '$error'});
      }
    }
    _cartReady = true;
    _persistCart();
  }

  /// Guarda a venda a cada mudança (só a parte que muda a venda); vazia, apaga a guardada.
  void _persistCart() {
    if (!_cartReady) return;
    if (cart.isEmpty && cart.customer == null) {
      if (_savedCart != null || database.openCart != null) database.clearOpenCart();
      _savedCart = null;
      return;
    }
    final json = jsonEncode(cartSnapshot(cart, paying: paying));
    if (json == _savedCart) return;
    database.saveOpenCart(json, now: _clock());
    _savedCart = json;
  }

  @override
  void notifyListeners() {
    // O desconto do caixa muda sem refazer os automáticos: as partes do cupom e do DVA acompanham.
    _checkDvas();
    cart.applyCouponDiscount();
    _persistCart();
    super.notifyListeners();
  }

  /// Busca e escolha de cliente (com internet, ou entre os guardados no terminal).
  final CustomerService? customers;

  /// CEP e rua para os endereços (cadastro de cliente e entrega).
  final PostalService? postal;

  /// Consulta da taxa de entrega no Flow (pela central).
  final Future<Map<String, dynamic>> Function(Map<String, Object?> data)? deliveryFeeQuote;

  /// Entregas da loja (com internet) e o início da baixa (prende a entrega ao turno deste caixa).
  final Future<Map<String, dynamic>> Function()? fetchDeliveries;
  final Future<Map<String, dynamic>> Function(String deliveryId, String cashSessionId)? claimDelivery;

  /// Botão Retaguarda (com internet): a central devolve o endereço da retaguarda e [openBrowser] o
  /// abre no navegador do computador.
  final Future<String> Function()? webUrl;
  final Future<bool> Function(Uri url)? openBrowser;

  /// Anotações e encomendas (com internet): as pendentes da loja e a entrega da encomenda ao cliente.
  final Future<Map<String, dynamic>> Function(String userId)? fetchPurchaseRequests;
  final Future<Map<String, dynamic>> Function(String requestId, String userId)? deliverPurchaseRequest;

  /// Corrigir endereço da entrega parada no Flow (com internet).
  final Future<Map<String, dynamic>> Function(String deliveryId, String userId, String address, String? reference)? correctDeliveryAddress;

  /// Estoque do produto nas filiais do grupo (com internet).
  final Future<List<Map<String, dynamic>>> Function(String productId)? networkStock;

  /// Preços da concorrência do produto, do Catálogo pela central (com internet), para o operador.
  final Future<Map<String, dynamic>> Function(String productId, String operatorId)? competitorPrices;

  /// Últimas vendas do produto na filial (central, com internet), para a janela do desconto.
  final Future<List<Map<String, dynamic>>> Function(String productId, String operatorId)? productSales;

  /// Produto sem estoque esperando a autorização do gerente.
  PendingZeroStock? pendingZeroStock;

  /// Produto por peso esperando o peso (a tela de venda abre a janela).
  PendingWeight? pendingWeight;

  /// Imagens dos produtos por peso guardadas no aparelho.
  ProductImageStore? productImages;

  /// Última página aberta na tela dos produtos por peso.
  String? weightPage;

  /// Orçamentos da loja (com internet): a lista dos pendentes e a busca pela plaquinha ou pelo cupom.
  final Future<List<Map<String, dynamic>>> Function()? openQuotes;
  final Future<Map<String, dynamic>> Function(String key)? findQuote;

  /// Devolução (com internet): a venda pelo código do comprovante e o documento para a sangria.
  final Future<Map<String, dynamic>> Function(String code)? saleForReturn;
  final Future<Map<String, dynamic>> Function(String code)? returnDocument;

  /// Crédito de devolução pelo código D (com internet; sem internet, os créditos deste terminal).
  final Future<Map<String, dynamic>> Function(String code)? returnCredit;

  /// Cashback na central (só com internet): saldo, reserva do uso e liberação.
  final Future<Map<String, dynamic>> Function(String customerId)? cashbackBalance;
  final Future<Map<String, dynamic>> Function(String customerId, double amount, double saleTotal)? cashbackReserve;

  /// Cupom de desconto na central: reserva, liberação e os que o cliente ganhou com a venda.
  final Future<Map<String, dynamic>> Function(String code, String? customerId)? couponReserve;
  final Future<void> Function(String reservationId)? couponRelease;
  final Future<List<Map<String, dynamic>>> Function(String saleId, String customerId, List<Map<String, Object?>> items)? couponAward;

  /// Desconto DVA na central: concorrentes e saldo, reserva da verba e liberação.
  final Future<Map<String, dynamic>> Function(String userId, String saleRef)? dvaOptions;
  final Future<Map<String, dynamic>> Function(Map<String, Object?> data)? dvaReserve;
  final Future<void> Function(List<String> reservationIds)? dvaRelease;
  final Future<void> Function(String reservationId)? cashbackRelease;

  /// PBM pela central (só com internet): programas da loja, autorização, confirmação e desfazer.
  final Future<List<Map<String, dynamic>>> Function()? pbmPrograms;
  final Future<Map<String, dynamic>> Function(String programId, String beneficiary, List<Map<String, Object?>> items)? pbmAuthorize;
  final Future<void> Function(String authorizationId, String saleId)? pbmConfirm;
  final Future<void> Function(String authorizationId, String reason)? pbmUndo;

  /// PIN vencido trocado no caixa: a central confere e devolve o hash e a data novos.
  final Future<({String pinHash, DateTime pinSetAt})> Function(String userId, String currentPin, String newPin)? changePin;

  /// Quem entrou com o PIN vencido: a tela pede o PIN novo antes de abrir o caixa.
  ({LocalUser user, String currentPin, bool grace})? pinChange;

  /// Pede à central o cancelamento da NFC-e (id da nota, motivo, supervisor). Com internet.
  final Future<Map<String, dynamic>> Function(String documentId, String reason, String supervisorId)? cancelNfce;

  /// Consulta de vendas na central: quem está no caixa e o filtro (de, até, tipos, situações). Com internet.
  final Future<Map<String, dynamic>> Function(String userId, Map<String, String> filter)? searchSales;

  /// Detalhe da venda ou do orçamento da consulta (quem está no caixa, sale|quote, id). Com internet.
  final Future<Map<String, dynamic>> Function(String userId, String kind, String id)? fetchSaleDetail;

  /// Impressão de uma venda da consulta (quem está no caixa, id da venda, reprint|check-coupon): a nota
  /// guardada na central ou os dados do cupom de conferência. Com internet.
  final Future<Map<String, dynamic>> Function(String userId, String saleId, String print)? fetchSalePrint;

  /// Separação dos pedidos de canais na central (caminho depois de /terminals/separation; com corpo, POST).
  final Future<Object?> Function(String path, Map<String, Object?>? body)? separationCall;

  /// Liberação à distância na central (caminho depois de /terminals/release-requests; com corpo, POST).
  final Future<Object?> Function(String path, Map<String, Object?>? body)? releaseCall;

  /// Impressão do DANFE A4 da NF-e de venda (null: o caixa não imprime A4).
  final DanfePrinter? danfePrinter;

  /// Último DANFE guardado (para a tela oferecer abrir de novo).
  String? lastDanfePath;

  /// A NF-e de venda (modelo 55) pode ser escolhida: o caixa emite nota, tem série 55 e o cliente da
  /// venda é PJ com cadastro completo.
  bool get nfeAvailable {
    final customer = cart.customer;
    if (nfce?.enabled != true || customer == null || database.nextFiscalNumber('55') == null) return false;
    return nfeRecipientOf(database.customerById(customer.id)) != null;
  }

  /// Troca o documento da venda entre NFC-e (65) e NF-e (55). A NF-e só quando disponível.
  void setFiscalModel(String model) {
    if (model == '55' && !nfeAvailable) return _fail('FA784');
    cart.fiscalModel = model == '55' ? '55' : '65';
    notice = null;
    notifyListeners();
  }

  /// Documento que já vem marcado para o cliente escolhido: NF-e para o contribuinte do ICMS (com
  /// IE), quando disponível; senão NFC-e.
  String _defaultFiscalModel() {
    final customer = cart.customer;
    if (customer == null || !nfeAvailable) return '65';
    return nfeRecipientOf(database.customerById(customer.id))?.ieIndicator == 1 ? '55' : '65';
  }
  /// Sincroniza agora (manda a fila para a central).
  final Future<void> Function()? syncNow;

  /// Atualização do PDV (null onde não há: testes e sistemas sem instalador).
  final PdvUpdater? updater;

  /// Controlados do orçamento esperando a receita, um por vez.
  /// Pagamento pedido com controlado sem receita: depois do último liberado, segue para o pagamento.
  bool _payAfterControlled = false;

  /// Orçamento esperando a receita dos controlados: termina sozinho depois dela.
  ({int? cardNumber, bool printCoupon})? _quoteAfterControlled;

  /// Controlado esperando a receita e o farmacêutico.
  PendingControlled? pendingControlled;

  final LocalDatabase database;
  final PosAuth auth;

  /// Rosto no PDV (câmera e modelos), quando o terminal tem: entrada e liberações pela câmera.
  FaceService? face;

  /// Impressora em uso (muda pela configuração do terminal).
  ReceiptPrinter Function() printer;

  /// Número do terminal, que forma o código da venda.
  final int? Function() terminalNumber;

  /// Chamado depois de gravar a venda: adianta o envio, sem esperar o próximo sinal de vida.
  final void Function()? onSaleSaved;

  /// Chamado depois do fechamento de caixa (momento seguro para a atualização automática).
  final Future<void> Function()? onShiftClosed;
  final LocalLogger? logger;
  final DateTime Function() _clock;

  /// A hora do PDV (o relógio do controlador): as telas validam datas por ela, não pelo relógio direto.
  DateTime get now => _clock();

  LocalUser? operator;
  LocalCashSession? session;

  /// Terminal de orçamento: sem entrada de operador nem turno; cada orçamento é do vendedor.
  bool get quoteMode => database.terminalProfile == 'quote';

  /// Quem responde pelos limites de desconto: no caixa, o operador; no orçamento, o vendedor.
  LocalUser? get actor => quoteMode ? cart.seller : operator;

  /// Tela bloqueada (fundo preto) ao abrir a tela de venda e depois de concluir a venda ou o
  /// orçamento, até identificar o vendedor do próximo atendimento. Terminal com vendedor padrão não
  /// bloqueia.
  bool sellerLock = false;

  /// O bloqueio veio de uma venda ou orçamento concluído (a tela mostra o que foi concluído e o
  /// troco); ao abrir a tela de venda, não.
  bool sellerLockAfterSale = false;

  /// Depois de concluir: o vendedor padrão já entra; sem ele, bloqueia pedindo o vendedor.
  void _lockForNextSeller() {
    _sellerScanPending = false;
    _applyFixedSeller();
    sellerLock = cart.seller == null;
    sellerLockAfterSale = sellerLock;
  }

  /// Ao abrir a tela de venda (caixa, orçamento ou autoatendimento): sem vendedor na venda, a tela
  /// preta já pede o vendedor, como depois de concluir uma venda. O vendedor padrão do terminal entra
  /// sozinho e não bloqueia; venda guardada com vendedor também não. Chamado na montagem da tela: não
  /// avisa os ouvintes (a tela lê o estado ao se desenhar).
  void lockForSellerOnOpen() {
    if (sellerLock || paying || !cart.isEmpty) return;
    _applyFixedSeller();
    sellerLock = cart.seller == null;
    sellerLockAfterSale = false;
  }

  /// Vendedor fixo do terminal (autoatendimento) entra sozinho.
  void _applyFixedSeller() {
    // Vendedor lido no cupom esperando o PIN: o fixo não volta no lugar dele.
    if (cart.seller != null || _sellerScanPending) return;
    final id = database.fixedSellerId;
    if (id != null) cart.seller = database.userById(id);
  }

  /// O vendedor se identifica com o código (e o PIN, se a filial exigir). Precisa poder orçar ou vender.
  Future<bool> identifySeller(String code, [String pin = '']) async {
    if (busy) return false;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final LocalUser user;
      if (database.sellerPinRequired) {
        user = await auth.verify(code, pin, purpose: AuthPurpose.seller);
      } else {
        final number = int.tryParse(code.trim());
        final found = number == null ? null : database.userByCode(number);
        if (found == null) throw const PosException('FA880');
        user = found;
      }
      if (!user.can('sales.quote') && !user.can('sales.sell')) throw const PosException('FA880');
      cart.seller = user;
      sellerLock = false;
      pendingSellerCode = null;
      _sellerScanPending = false;
      info = null;
      logger?.info('Vendedor identificado', fields: {'seller_code': user.code});
      return true;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Código do vendedor lido no cupom de conferência (V42) quando a filial exige o PIN: o painel do
  /// vendedor já vem com o código e o cursor no PIN. O painel pega o código uma vez só.
  String? pendingSellerCode;

  /// O vendedor lido no cupom ainda não digitou o PIN (o vendedor padrão do terminal espera).
  bool _sellerScanPending = false;

  String? takePendingSellerCode() {
    final code = pendingSellerCode;
    pendingSellerCode = null;
    return code;
  }

  /// Vendedor lido no cupom de conferência (V42): a mesma regra de quando ele se identifica. Com PIN na
  /// filial, o painel do vendedor pede o PIN; sem PIN, já troca (os itens ficam).
  void _scanSeller(int code) {
    final current = cart.seller;
    if (current != null && current.code == code) {
      info = 'Vendedor: ${current.name}.';
      notifyListeners();
      return;
    }
    final user = database.userByCode(code);
    if (user == null || (!user.can('sales.quote') && !user.can('sales.sell'))) return _fail('FA880');
    if (database.sellerPinRequired) {
      cart.seller = null;
      pendingSellerCode = '$code';
      _sellerScanPending = true;
      info = 'Vendedor ${user.name}: digite o PIN.';
      notifyListeners();
      return;
    }
    unawaited(identifySeller('$code'));
  }

  /// CPF/CNPJ na nota lido no cupom de conferência (C + documento): a mesma conferência do F1. O log
  /// não leva o documento.
  void _scanInvoiceDocument(String document) {
    final error = setInvoiceDocument(document);
    if (error != null) return _fail(error);
    info = '${document.length == 11 ? 'CPF' : 'CNPJ'} na nota: ${maskedInvoiceDocument(document)}.';
    logger?.info('CPF/CNPJ na nota pelo cupom de conferência');
    notifyListeners();
  }

  /// Vendedor desta venda ou orçamento (o fixo do terminal entra sozinho).
  LocalUser? get seller {
    _applyFixedSeller();
    return cart.seller;
  }

  /// Troca o vendedor (os itens ficam).
  void changeSeller() {
    cart.seller = null;
    notifyListeners();
  }

  /// Último orçamento concluído neste terminal (para reimprimir).
  CompletedSale? lastQuote;
  final cart = Cart();
  bool paying = false;
  bool busy = false;

  /// Pix por QR Code aberto no pagamento agora: o caixa e o tablet mostram o mesmo. Nulo: nenhum.
  PixCharge? pixCharge;

  /// Mostra (ou tira) o QR Code do Pix. Mesmo texto: nada muda.
  void showPix(PixCharge? charge) {
    if (charge?.code == pixCharge?.code) return;
    pixCharge = charge;
    notifyListeners();
  }

  /// Identificador da venda no extrato do banco: caixa e número da próxima venda (ex.: CX4V000123).
  String get pixTxid => 'CX${terminalNumber() ?? 0}V${database.nextSaleNumber.toString().padLeft(6, '0')}';
  ErrorDisplay? notice;
  CompletedSale? lastSale;

  /// Aviso que não é erro (por exemplo, venda concluída).
  String? info;

  /// Resultado da última busca por nome.
  List<SaleProduct> results = const [];

  void _fail(String code) {
    notice = ErrorDisplay.fromCode(code);
    notifyListeners();
  }

  void clearNotice() {
    notice = null;
    info = null;
    notifyListeners();
  }

  Future<void> login(String code, String pin) async {
    if (busy) return;
    busy = true;
    notice = null;
    info = null;
    notifyListeners();
    try {
      final user = await auth.verify(code, pin, permission: 'sales.sell', purpose: AuthPurpose.login);
      // PIN vencido pelo prazo do perfil: pede o novo antes de abrir o caixa.
      final age = pinAge(setAt: user.pinSetAt, maxAgeDays: user.pinMaxAgeDays, now: _clock());
      if (age != PinAge.current) {
        pinChange = (user: user, currentPin: pin, grace: age == PinAge.expiredGrace);
        return;
      }
      operator = user;
      session = database.openCashSession;
      logger?.info('Operador entrou no PDV', fields: {'user_code': operator!.code});
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Troca o PIN vencido: confere a regra aqui, manda à central e entra. Sem internet, dentro da
  /// tolerância de 1 dia, entra assim mesmo e avisa; depois dela, só com a troca.
  Future<void> changeExpiredPin(String newPin, String confirmation) async {
    final pending = pinChange;
    if (pending == null || busy) return;
    notice = null;
    info = null;
    if (newPin != confirmation) {
      notice = ErrorDisplay.fromCode('FA645');
      notifyListeners();
      return;
    }
    if (!isAcceptablePin(newPin, pending.user.pinComplexity)) {
      notice = ErrorDisplay.fromCode(pinRuleError(pending.user.pinComplexity));
      notifyListeners();
      return;
    }
    if (newPin == pending.currentPin) {
      notice = ErrorDisplay.fromCode('FA643');
      notifyListeners();
      return;
    }
    final send = changePin;
    busy = true;
    notifyListeners();
    try {
      if (send == null) throw const ApiException('FA001');
      final saved = await send(pending.user.id, pending.currentPin, newPin);
      database.updateUserPin(pending.user.id, pinHash: saved.pinHash, pinSetAt: saved.pinSetAt);
      pinChange = null;
      operator = database.userById(pending.user.id) ?? pending.user;
      session = database.openCashSession;
      info = 'PIN trocado. Use o PIN novo a partir de agora.';
      logger?.info('PIN vencido trocado no PDV', fields: {'user_code': pending.user.code});
    } on ApiException catch (error) {
      if (error.code == 'FA001' && pending.grace) {
        // Sem internet, ainda no dia de tolerância: entra e troca depois.
        pinChange = null;
        operator = pending.user;
        session = database.openCashSession;
        info = 'Sem internet: o PIN venceu e precisa ser trocado na próxima entrada com internet.';
      } else {
        notice = ErrorDisplay.fromCode(error.code == 'FA001' ? 'FA644' : error.code);
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Desiste da troca e volta para a tela de entrada.
  void cancelPinChange() {
    pinChange = null;
    notice = null;
    notifyListeners();
  }

  /// Quem digitou este código não tem como entrar sozinho aqui (só câmera ou só digital, sem o
  /// aparelho): a tela pede a liberação do gerente.
  bool loginNeedsRelease(String code) {
    final user = auth.userByCodeText(code);
    return user != null && auth.needsRelease(user);
  }

  /// Entrada pelo rosto: a câmera reconheceu a pessoa (com prova de vida e o desafio).
  void loginWithFace(LocalUser user) {
    if (busy) return;
    notice = null;
    info = null;
    try {
      operator = auth.acceptFace(user, permission: 'sales.sell');
      session = database.openCashSession;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
    }
    notifyListeners();
  }

  /// Rosto não reconhecido entre os cadastrados deste terminal.
  void faceNotRecognized() {
    notice = ErrorDisplay.fromCode('FA825');
    notifyListeners();
  }

  /// Quem autoriza o cadastro do rosto: código e PIN de quem tem "Cadastrar o rosto no PDV".
  Future<LocalUser?> faceEnroller(String code, String pin) async {
    try {
      final enroller = await auth.verify(code, pin, anyTerminal: true);
      if (!enroller.can('users.biometrics')) throw const PosException('FA822');
      notice = null;
      return enroller;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return null;
    } finally {
      notifyListeners();
    }
  }

  /// Cadastra o rosto lido: vale neste terminal na hora e sobe para a central com o consentimento.
  void enrollFace({
    required LocalUser person,
    required LocalUser enroller,
    required List<double> template,
    required String model,
    required String termVersion,
    required DateTime consentedAt,
  }) {
    const uuid = Uuid();
    final now = _clock();
    final bytes = templateBytes(template);
    database.saveFaceEnrollment({
      'id': uuid.v7(),
      'user_id': person.id,
      'enrolled_by': enroller.id,
      'enrolled_at': now.toUtc().toIso8601String(),
      'model': model,
      'template': base64.encode(bytes),
      'consent': {'id': uuid.v7(), 'term_version': termVersion, 'consented_at': consentedAt.toUtc().toIso8601String()},
    }, template: bytes, now: now);
    logger?.info('Rosto cadastrado', fields: {'user_code': person.code, 'enroller_code': enroller.code});
    info = 'Rosto de ${person.name} cadastrado.';
    notifyListeners();
    onSaleSaved?.call();
  }

  /// Entrada liberada pelo gerente (código e PIN dele), com registro dos dois.
  Future<void> releaseLogin(String code, String managerCode, String managerPin) async {
    if (busy) return;
    busy = true;
    notice = null;
    info = null;
    notifyListeners();
    try {
      operator = await auth.release(code, managerCode, managerPin, permission: 'sales.sell');
      session = database.openCashSession;
      logger?.info('Operador entrou no PDV com a liberação do gerente', fields: {'user_code': operator!.code});
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Sai do caixa. A venda em andamento fica (guardada) para quem entrar depois: só sai da tela
  /// concluída ou cancelada.
  void logout() {
    operator = null;
    sellerLock = false;
    _sellerScanPending = false;
    pendingControlled = null;
    _payAfterControlled = false;
    _quoteAfterControlled = null;
    marginPending = false;
    pendingZeroStock = null;
    pendingWeight = null;
    results = const [];
    notice = null;
    info = null;
    notifyListeners();
  }

  void openShift(int openingFloatCents) {
    final current = operator;
    if (current == null) return;
    session = database.openSession(operator: current, openingFloatCents: openingFloatCents, now: _clock());
    logger?.info('Turno aberto', fields: {'user_code': current.code});
    onSaleSaved?.call();
    notifyListeners();
  }

  /// Leitura do código de barras (ou o código do produto). Texto sem número busca por nome.
  void scan(String text) {
    final value = text.trim();
    if (value.isEmpty) return;
    notice = null;
    info = null;
    // Cupom do orçamento: traz o vendedor junto.
    if (!quoteMode && RegExp(r'^[Oo]\d+-\d{6,}$').hasMatch(value)) {
      unawaited(loadQuote(value.toUpperCase()));
      return;
    }
    // Cupom de conferência: CPF/CNPJ na nota, vendedor e produto com a quantidade.
    final special = parseScanCode(value);
    if (special case InvoiceDocumentScan(:final document)) return _scanInvoiceDocument(document);
    // Pedido separado: nada entra na venda.
    if (cart.locked) return _fail('FA900');
    if (special case CouponScan(:final code)) {
      unawaited(useCoupon(code));
      return;
    }
    if (special case SellerScan(:final code)) return _scanSeller(code);
    _applyFixedSeller();
    if (cart.seller == null) return _fail('FA881');
    if (special case QuantityScan(:final quantityMilli, :final code)) {
      if (quantityMilli <= 0) return _fail('FA975');
      final product = database.saleProductByCode(code);
      if (product == null) return _fail('FA970');
      // Por peso, o número antes do código é o peso (0,35*código).
      if (product.soldByWeight) {
        if (cart.checkout && _inCheckout(product)) return _checkoutWeight(product, weightMilli: quantityMilli);
        return add(product, weightMilli: quantityMilli);
      }
      if (cart.checkout && quantityMilli % 1000 == 0) return _checkoutRead(product, quantityMilli ~/ 1000);
      add(product, quantityMilli: quantityMilli);
      return;
    }
    if (RegExp(r'^\d+$').hasMatch(value)) {
      final product = database.saleProductByCode(value);
      if (product == null) return _fail('FA970');
      if (cart.checkout) return _checkoutRead(product, 1);
      add(product);
      return;
    }
    results = database.searchSaleProducts(value);
    if (results.isEmpty) return _fail('FA970');
    notifyListeners();
  }

  /// Sugestões enquanto o operador digita o nome (autocompletar). Sem achar nada, só limpa a lista.
  void suggest(String text) {
    final next = database.searchSaleProducts(text);
    results = next;
    notifyListeners();
  }

  void clearResults() {
    if (results.isEmpty) return;
    results = const [];
    notifyListeners();
  }

  /// O item que veio da central é de produto vendido por peso?
  bool soldByWeight(Object? productCode) => database.saleProductByCode('$productCode')?.soldByWeight ?? false;

  /// Produto escolhido na tela dos produtos por peso: na conferência, vale como a leitura do código.
  void pick(SaleProduct product) {
    if (cart.checkout && !cart.locked && _inCheckout(product)) return _checkoutWeight(product);
    add(product);
  }

  /// No autoatendimento quem digita o peso é o cliente: um responsável confirma. Com a balança
  /// integrada, o peso lido por ela deixa de precisar.
  bool get weightNeedsRelease => screen == 'self_service';

  /// Peso informado na janela (e confirmado, no autoatendimento): o produto entra na venda.
  void confirmWeight(int weightMilli, {LocalUser? releasedBy}) {
    final pending = pendingWeight;
    if (pending == null) return;
    pendingWeight = null;
    if (weightNeedsRelease && releasedBy == null) return _fail('FA757');
    final product = pending.product;
    add(product, weightMilli: weightMilli, weighed: true, weighedBy: releasedBy);
    if (notice == null && pendingZeroStock == null) _recordWeighed(product, weightMilli, releasedBy);
  }

  void _recordWeighed(SaleProduct product, int weightMilli, LocalUser? weighedBy) {
    if (weighedBy == null) return;
    _recordChange(ItemChange.weigh, product, product.priceCents!, previousMilli: 0, quantityMilli: weightMilli, releasedBy: weighedBy);
  }

  void cancelWeight() {
    pendingWeight = null;
    notifyListeners();
  }

  /// [weightMilli]: peso que veio com o produto. Sem ele, o produto vendido por peso espera o peso; no
  /// autoatendimento espera também a confirmação ([weighed]: já passou por ela).
  void add(SaleProduct product, {int quantityMilli = 1000, int? weightMilli, bool weighed = false, LocalUser? weighedBy}) {
    // Pedido separado: os itens não mudam.
    if (cart.locked) return _fail('FA900');
    // A taxa de entrega só entra pela entrega (F5): à mão, ela entraria em dobro.
    if (product.id == database.deliveryFeeProductId) return _fail('FA618');
    _applyFixedSeller();
    if (cart.seller == null) return _fail('FA881');
    // Na conferência, o produto do orçamento só conta pela leitura (ou por Conferir quantidade).
    if (cart.checkout && _inCheckout(product)) return _fail('FA714');
    // Consumo interno, brinde e imobilizado não são vendidos (antes de conferir o estoque).
    if (!product.sellable) return _fail('FA694');
    if (product.soldByWeight) {
      if (product.priceCents == null) return _fail('FA974');
      if (weightMilli == null || (weightNeedsRelease && !weighed)) {
        pendingWeight = PendingWeight(product: product, suggestedMilli: weightMilli);
        results = const [];
        notice = null;
        notifyListeners();
        return;
      }
      quantityMilli = weightMilli;
    }
    _lastProductId = product.id;
    try {
      final quantity = product.barcodeFractionMilli == null
          ? quantityMilli
          : (quantityMilli * product.barcodeFractionMilli! / 1000).round();
      // Estoque negativo (por encomenda e controlado têm regra própria): quem tem "Vender com estoque
      // negativo" segue; quem não tem chama o supervisor. No autoatendimento, sempre o supervisor.
      if (_stockShort(product, quantity)) {
        final user = actor;
        if (!stockReleaseAlwaysAsks && user != null && user.can('sales.zero_stock_release')) {
          final same = cart.lines.where((line) =>
              !product.soldByWeight && line.product.id == product.id && line.batchId == product.batchId &&
              line.zeroStockRelease?.supervisorId == user.id && line.quoteId == null &&
              line.manualDiscountCents == 0 && line.controlled == null && !line.needsStockRelease).firstOrNull;
          if (same != null) {
            same.quantityMilli += quantity;
            _checkoutAdded(product, quantity);
            reprice();
            results = const [];
            notice = null;
            notifyListeners();
            return;
          }
          final line = cart.add(product, quantityMilli: quantityMilli, quote: quoteMode, merge: false);
          line.zeroStockRelease = (
            supervisorId: user.id,
            supervisorName: user.name,
            minutesOffline: _offlineMinutes,
            stockMilli: product.stockMilli,
          );
          _checkoutAdded(product, line.quantityMilli);
          reprice();
          results = const [];
          notice = null;
          notifyListeners();
          return;
        }
        pendingZeroStock = PendingZeroStock(product: product, quantityMilli: quantityMilli, minutesOffline: _offlineMinutes, weighedBy: weighedBy);
        results = const [];
        notice = null;
        notifyListeners();
        return;
      }
      // No orçamento, o controlado entra sem a receita: ela é do caixa.
      cart.add(product, quantityMilli: quantityMilli, quote: quoteMode);
      _checkoutAdded(product, quantity);
      reprice();
      results = const [];
      notice = null;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
    }
    notifyListeners();
  }

  /// O produto é de um item conferido do orçamento?
  bool _inCheckout(SaleProduct product) => cart.lines.any((line) => line.product.id == product.id && line.checkedMilli != null);

  /// Produto que entrou na venda durante a conferência, fora do orçamento: fica na auditoria.
  void _checkoutAdded(SaleProduct product, int quantityMilli) {
    if (!cart.checkout) return;
    cart.checkoutEvents.add(_checkoutEvent('added', product: product, quantityMilli: quantityMilli));
  }

  Map<String, Object?> _checkoutEvent(String kind, {SaleProduct? product, int? quantityMilli}) => {
    'kind': kind,
    if (product != null) 'product_id': product.id,
    if (quantityMilli != null) 'quantity': (quantityMilli / 1000).toStringAsFixed(3),
    'user_id': operator?.id,
    'at': _clock().toUtc().toIso8601String(),
  };

  /// Leitura na conferência: [reads] leituras do código (o código de caixa vale a fração dele).
  /// Produto do orçamento conta como conferido; o que passa do orçamento só avisa; produto fora do
  /// orçamento entra na venda.
  void _checkoutRead(SaleProduct product, int reads, {bool typed = false}) {
    final quantity = reads * (product.barcodeFractionMilli ?? 1000);
    final lines = [for (final line in cart.lines) if (line.product.id == product.id && line.checkedMilli != null) line];
    if (lines.isEmpty) {
      add(product, quantityMilli: reads * 1000);
      return;
    }
    if (product.soldByWeight) return _checkoutWeight(product, packages: reads, typed: typed);
    final remaining = lines.fold(0, (sum, line) => sum + line.uncheckedMilli);
    if (remaining == 0) return _fail('FA712');
    if (quantity > remaining) return _fail('FA713');
    var left = quantity;
    for (final line in lines) {
      final take = math.min(left, line.uncheckedMilli);
      line.checkedMilli = line.checkedMilli! + take;
      left -= take;
      if (left == 0) break;
    }
    if (typed) cart.checkoutEvents.add(_checkoutEvent('quantity', product: product, quantityMilli: quantity));
    final checked = lines.fold(0, (sum, line) => sum + math.min(line.checkedMilli!, line.quantityMilli));
    final expected = lines.fold(0, (sum, line) => sum + line.quantityMilli);
    results = const [];
    notice = null;
    info = 'Conferido: ${product.name} (${formatMilli(checked)} de ${formatMilli(expected)}).';
    notifyListeners();
  }

  /// Conferência do que é vendido por peso: cada leitura confirma um pacote, com o peso do orçamento.
  /// Com o peso junto do código, confirma o pacote daquele peso.
  void _checkoutWeight(SaleProduct product, {int packages = 1, int? weightMilli, bool typed = false}) {
    final open = [for (final line in cart.lines) if (line.product.id == product.id && line.uncheckedMilli > 0) line];
    if (open.isEmpty) return _fail('FA712');
    final chosen = [for (final line in open) if (weightMilli == null || line.quantityMilli == weightMilli) line];
    if (chosen.isEmpty) return _fail('FA446');
    if (packages > chosen.length) return _fail('FA713');
    final done = chosen.take(packages).toList();
    for (final line in done) {
      line.checkedMilli = line.quantityMilli;
    }
    if (typed) {
      cart.checkoutEvents.add(_checkoutEvent('quantity', product: product, quantityMilli: done.fold(0, (sum, line) => sum! + line.quantityMilli)));
    }
    results = const [];
    notice = null;
    info = 'Conferido: ${product.name} (${done.map((line) => line.quantityText).join(' + ')}).';
    notifyListeners();
  }

  /// Conferir quantidade (quantidades grandes): o código e quantas leituras ele vale. Fica na
  /// auditoria da venda. Produto fora do orçamento entra na venda com essa quantidade.
  /// Devolve true quando conferiu (ou o produto entrou, ou espera a liberação do estoque).
  bool checkoutQuantity(String code, int reads) {
    if (!cart.checkout || paying) return false;
    notice = null;
    info = null;
    final product = reads <= 0 ? null : database.saleProductByCode(code.trim());
    if (reads <= 0) {
      _fail('FA975');
    } else if (product == null) {
      _fail('FA970');
    } else {
      _checkoutRead(product, reads, typed: true);
    }
    return notice == null;
  }

  /// Reinicia a conferência: tudo volta a conferir, e a liberação (se houve) deixa de valer.
  void resetCheckout() {
    if (!cart.checkout || paying || busy) return;
    for (final line in cart.lines) {
      if (line.checkedMilli != null) line.checkedMilli = 0;
    }
    cart.checkoutRelease = null;
    cart.checkoutEvents.add(_checkoutEvent('reset'));
    notice = null;
    info = 'Conferência reiniciada: passe de novo os itens do orçamento.';
    logger?.info('Conferência reiniciada', fields: {'items': cart.lines.length});
    notifyListeners();
  }

  /// Falta conferir e ninguém liberou: o pagamento espera.
  bool get checkoutBlocks => cart.checkout && cart.checkoutPending.isNotEmpty && cart.checkoutRelease == null;

  /// Libera a venda sem conferir tudo (código e PIN de quem tem a permissão). Devolve true quando liberou.
  Future<bool> releaseCheckout(String code, String pin) async {
    if (!checkoutBlocks || busy) return false;
    final supervisor = await authorize('pdv.checkout_release', code, pin, allowSelf: true);
    if (supervisor == null) return false;
    cart.checkoutRelease = (supervisorId: supervisor.id, supervisorName: supervisor.name, at: _clock().toUtc().toIso8601String());
    logger?.warn('Venda liberada sem conferência', fields: {'pending': cart.checkoutPending.length, 'supervisor_code': supervisor.code});
    notice = null;
    info = 'Liberado por ${supervisor.name}: a venda pode ser finalizada sem conferir tudo.';
    notifyListeners();
    return true;
  }

  /// Minutos desde a última descida concluída (vazio se nunca desceu).
  int? get minutesWithoutSync {
    final last = database.syncState.lastPullAt;
    return last == null ? null : _clock().difference(last).inMinutes;
  }

  /// Tempo mínimo sem sincronizar para aceitar a venda sem estoque (filial ou terminal).
  int get offlineZeroStockMinutes => (database.fiscal?['offline_zero_stock_minutes'] as num?)?.toInt() ?? 30;

  /// O item deixaria o estoque negativo? Por encomenda, controlado (o lote é conferido na receita),
  /// serviço (sem estoque) e sem preço ficam de fora.
  bool _stockShort(SaleProduct product, int quantityMilli) =>
      product.id != database.deliveryFeeProductId && !product.isService && product.status != 'on_order' && product.controlledClass == null && product.priceCents != null &&
      product.stockMilli - cart.quantityOf(product.id) - quantityMilli < 0;

  /// Minutos sem sincronizar, só quando passa do tempo da filial (o terminal está sem internet).
  int? get _offlineMinutes {
    final minutes = minutesWithoutSync;
    return minutes != null && minutes >= offlineZeroStockMinutes ? minutes : null;
  }

  /// No autoatendimento quem está na tela é o cliente: a liberação pede sempre o código e o PIN.
  bool get stockReleaseAlwaysAsks => screen == 'self_service';

  /// Quem tem "Vender com estoque negativo" libera com o código e o PIN (no caixa ou no orçamento).
  Future<void> approveZeroStock(String code, String pin) async {
    final pending = pendingZeroStock;
    if (pending == null || busy) return;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final supervisor = await _supervisor(code, pin);
      if (!supervisor.can('sales.zero_stock_release')) throw const PosException('FA981');
      final line = cart.add(pending.product, quantityMilli: pending.quantityMilli, quote: quoteMode, merge: false);
      line.zeroStockRelease = (
        supervisorId: supervisor.id,
        supervisorName: supervisor.name,
        minutesOffline: pending.minutesOffline,
        stockMilli: pending.product.stockMilli,
      );
      _checkoutAdded(pending.product, line.quantityMilli);
      _recordWeighed(pending.product, line.quantityMilli, pending.weighedBy);
      reprice();
      pendingZeroStock = null;
      logger?.warn('Venda com estoque negativo liberada', fields: {
        'product_code': pending.product.code,
        'supervisor_code': supervisor.code,
        'minutes_offline': pending.minutesOffline,
      });
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  void cancelZeroStock() {
    pendingZeroStock = null;
    notifyListeners();
  }

  /// Recalcula a venda com as condições de agora: preço atual da loja e o desconto de cada item na
  /// mesma fração. Roda a cada mudança (itens, quantidade, cliente, pagamento). As regras por cliente
  /// e por forma de pagamento entram aqui quando chegarem (Etapa 7). Se o total mudar com pagamento
  /// lançado, o pagamento é refeito.
  /// Contexto da venda para os descontos automáticos, com outras formas de pagamento se pedido.
  DiscountContext _discountContext({List<String>? methods}) {
    final now = _clock();
    final local = now.toLocal();
    final customer = cart.customer;
    return DiscountContext(
      at: now,
      today: DateTime(local.year, local.month, local.day),
      branchId: (database.fiscal?['branch'] as Map?)?['id'] as String?,
      paymentMethods: methods ?? [for (final payment in cart.payments) payment.method.code],
      hasCustomer: customer != null,
      customerGroupId: customer?.groupId,
      customerBirthDate: customer?.birthDate,
      agreementIds: [
        for (final payment in cart.payments)
          if (payment.agreementId != null) payment.agreementId!,
      ],
      coupon: cart.coupon,
    );
  }

  List<DiscountLine> get _discountLines => [
    for (var index = 0; index < cart.lines.length; index += 1)
      DiscountLine(
        line: index + 1,
        quantityMilli: cart.lines[index].quantityMilli,
        unitPriceCents: cart.lines[index].unitPriceCents,
        subject: cart.lines[index].product.discountSubject.isEmpty
            ? {'id': cart.lines[index].product.id}
            : cart.lines[index].product.discountSubject,
      ),
  ];

  /// Refaz os descontos automáticos da venda (motor de regras, igual à central).
  void applyAutoDiscounts() {
    final result = calculateDiscounts(database.discountRules, _discountLines, _discountContext());
    for (var index = 0; index < cart.lines.length; index += 1) {
      final line = cart.lines[index];
      // A taxa de entrega não entra nos descontos automáticos.
      line.autoDiscountCents = line.pbm == null && !line.deliveryFee ? result[index].totalCents : 0;
      line.autoApplied = line.pbm == null && !line.deliveryFee ? result[index].applied : const [];
    }
    _checkSaleCoupon();
    _checkDvas();
    cart.applyCouponDiscount();
  }

  /// Último produto lançado (ou com a quantidade mudada): a faixa do desconto por quantidade é a dele.
  String? _lastProductId;

  /// Texto da faixa "Leve X, pague Y" ou progressivo do último produto lançado; vazio sem a oferta.
  String? get quantityOffer {
    final lines = [for (final line in cart.lines) if (line.product.id == _lastProductId) line];
    if (lines.isEmpty) return null;
    // O motor conta por item: com o produto em mais de um item (lotes), vale o de maior quantidade.
    final line = lines.reduce((a, b) => b.quantityMilli > a.quantityMilli ? b : a);
    return quantityOfferText(database.discountRules, line, _discountContext());
  }

  /// Oferta de agora para 1 unidade do produto, sem cliente, forma de pagamento nem cupom: o preço com
  /// as promoções e os descontos do produto (o mesmo motor da venda). Regra da venda toda (valor mínimo
  /// da compra) não é oferta do produto. Sem preço ou sem desconto, nada.
  static const _offerKinds = {'product', 'promotion', 'quantity'};

  ({int priceCents, String name, DateTime? until})? offerFor(SaleProduct product) {
    final price = product.priceCents;
    if (price == null || price <= 0) return null;
    final now = _clock();
    final local = now.toLocal();
    final rules = [
      for (final rule in database.discountRules)
        if (_offerKinds.contains(rule['kind'])) rule,
    ];
    final result = calculateDiscounts(
      rules,
      [
        DiscountLine(
          line: 1,
          quantityMilli: 1000,
          unitPriceCents: price,
          subject: product.discountSubject.isEmpty ? {'id': product.id} : product.discountSubject,
        ),
      ],
      DiscountContext(
        at: now,
        today: DateTime(local.year, local.month, local.day),
        branchId: (database.fiscal?['branch'] as Map?)?['id'] as String?,
      ),
    ).single;
    if (result.totalCents <= 0) return null;
    final applied = result.applied;
    // Uma regra só: mostra até quando vale; com várias somadas, vale a que acaba primeiro.
    DateTime? until;
    for (final item in applied) {
      final rule = rules.where((rule) => '${rule['id']}' == item.ruleId).firstOrNull;
      final to = DateTime.tryParse('${rule?['valid_to'] ?? ''}');
      if (to != null && (until == null || to.isBefore(until))) until = to;
    }
    final total = result.totalCents > price ? price : result.totalCents;
    return (priceCents: price - total, name: applied.map((item) => item.name).join(' + '), until: until);
  }

  /// Quanto falta se o resto for pago nesta forma (o desconto pela forma de pagamento já conta).
  int remainingIfPaidWith(PaymentMethod method) {
    final methods = [for (final payment in cart.payments) payment.method.code, method.code];
    final result = calculateDiscounts(database.discountRules, _discountLines, _discountContext(methods: methods));
    final discounts = [
      for (var index = 0; index < cart.lines.length; index += 1)
        math.min(cart.lines[index].grossCents, result[index].totalCents + cart.lines[index].manualDiscountCents),
    ];
    final coupon = cart.couponSharesOf(discounts);
    final dva = cart.dvaSharesOf([for (var index = 0; index < discounts.length; index += 1) discounts[index] + coupon[index]]);
    var total = 0;
    for (var index = 0; index < cart.lines.length; index += 1) {
      total += cart.lines[index].grossCents - discounts[index] - coupon[index] - dva[index];
    }
    final remaining = total - cart.paidCents;
    return remaining > 0 ? remaining : 0;
  }

  /// Cupom de desconto lido ou digitado no caixa: o antigo (regra de desconto, já no caixa) ou o da aba
  /// Cupons, reservado na central (só com internet). Vazio tira o cupom da venda. Vale um por venda.
  Future<bool> useCoupon(String text) async {
    final code = text.trim().toUpperCase();
    if (busy) return false;
    if (code.isEmpty) {
      removeCoupon();
      return true;
    }
    // O orçamento não prende o cupom: ele entra quando o caixa puxar o orçamento.
    if (quoteMode) {
      notice = null;
      info = 'O cupom é usado no caixa, ao fechar a venda.';
      notifyListeners();
      return false;
    }
    if (cart.locked) {
      _fail('FA900');
      return false;
    }
    if (cart.isEmpty) {
      notice = null;
      info = 'Lance os produtos antes de ler o cupom.';
      notifyListeners();
      return false;
    }
    if (cart.saleCoupon?.code == code) return true;
    final reserve = couponReserve;
    final old = database.discountRules.any((rule) => rule['kind'] == 'coupon' && rule['coupon'] == code);
    if (old || reserve == null) {
      if (!applyCoupon(code)) return false;
      if (cart.saleCoupon != null) {
        _dropSaleCoupon();
        reprice();
        notifyListeners();
      }
      return true;
    }
    busy = true;
    notice = null;
    info = null;
    notifyListeners();
    try {
      final customerId = cart.customer?.id;
      final coupon = SaleCoupon.fromJson(await reserve(code, customerId), customerId: customerId);
      _dropSaleCoupon();
      cart
        ..coupon = null
        ..saleCoupon = coupon;
      reprice();
      final cents = cart.couponDiscountCents;
      if (cents > 0) {
        info = 'Cupom ${coupon.name}: ${formatCents(cents)} de desconto.';
      } else {
        notice = ErrorDisplay.fromCode('FA456');
      }
      // O código vale dinheiro: não vai ao log.
      logger?.info('Cupom de desconto lançado', fields: {'coupon': coupon.name, 'discount_cents': cents});
      return true;
    } on ApiException catch (error) {
      notice = ErrorDisplay.fromCode(_offline(error.code) ? 'FA454' : error.code, traceId: error.traceId);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Tira o cupom da venda; o da central fica livre para outra venda.
  void removeCoupon() {
    if (cart.coupon == null && cart.saleCoupon == null) return;
    cart.coupon = null;
    _dropSaleCoupon();
    reprice();
    notice = null;
    notifyListeners();
  }

  /// Solta a reserva do cupom. Sem internet, a central libera sozinha em 2 horas.
  void _dropSaleCoupon() {
    final coupon = cart.saleCoupon;
    if (coupon == null) return;
    cart.saleCoupon = null;
    final release = couponRelease;
    if (release == null) return;
    unawaited(release(coupon.reservationId).catchError((Object error) {
      logger?.warn('Reserva de cupom não liberada', fields: {'error': '$error'});
    }));
  }

  /// O cupom sai da venda que ficou sem itens e, quando vale uma vez por cliente, se o cliente mudou.
  void _checkSaleCoupon() {
    final coupon = cart.saleCoupon;
    if (coupon == null) return;
    if (cart.isEmpty) return _dropSaleCoupon();
    if (coupon.oncePerCustomer && cart.customer?.id != coupon.customerId) {
      _dropSaleCoupon();
      info = 'O cupom ${coupon.name} era do outro cliente e saiu da venda: leia de novo.';
    }
  }

  static const dvaPermission = 'sales.dva_discount';

  /// O botão do DVA aparece? Só no caixa, com o turno aberto, para quem tem a permissão.
  bool get canDva => !quoteMode && screen != 'self_service' && session != null && dvaOptions != null && can(dvaPermission);

  /// Dá para lançar agora? Antes do pagamento, com produto que não seja do PBM nem a taxa de entrega.
  bool get dvaReady => canDva && !paying && !busy && !cart.locked && cart.lines.any(Cart.allowsDva);

  /// Reservas que esta venda segura na central: a que sair da venda (lançamento trocado, produto
  /// excluído, venda cancelada) é devolvida.
  final _dvaHeld = <String>{};

  /// Concorrentes e saldo do mês. Sem internet, FA465.
  Future<DvaOptions?> loadDva() async {
    final load = dvaOptions;
    final user = operator;
    if (!canDva || load == null || user == null) return null;
    notice = null;
    try {
      return DvaOptions.fromJson(await load(user.id, cart.dvaRef));
    } on ApiException catch (error) {
      notice = ErrorDisplay.fromCode(_offline(error.code) ? 'FA465' : error.code, traceId: error.traceId);
      notifyListeners();
      return null;
    }
  }

  /// Reserva a verba e lança o DVA no produto ou, sem [productId], na nota toda. Troca o que já houver.
  Future<bool> applyDva({
    required String? productId,
    required DvaCompetitor competitor,
    required int competitorPriceCents,
    required int amountCents,
  }) async {
    final reserve = dvaReserve;
    final user = operator;
    if (!dvaReady || reserve == null || user == null) return false;
    final old = cart.dvaOf(productId);
    final contents = productId == null ? cart.dvaContents : null;
    busy = true;
    notice = null;
    info = null;
    notifyListeners();
    try {
      final data = await reserve({
        'userId': user.id,
        'saleRef': cart.dvaRef,
        'competitorId': competitor.id,
        'scope': productId == null ? 'sale' : 'item',
        'productId': productId,
        'quantity': productId == null ? null : cart.dvaQuantityOf(productId) / 1000,
        'ourTotal': cart.dvaBaseCents(productId) / 100,
        'competitorPrice': competitorPriceCents / 100,
        'amount': amountCents / 100,
        'replaces': old?.reservationId,
      });
      final dva = SaleDva(
        reservationId: data['reservation_id']! as String,
        competitorName: competitor.name,
        competitorPriceCents: competitorPriceCents,
        reservedCents: amountCents,
        productId: productId,
        contents: contents,
      );
      // A central já soltou o lançamento trocado.
      _dvaHeld
        ..remove(old?.reservationId)
        ..add(dva.reservationId);
      cart.dvas
        ..remove(old)
        ..add(dva);
      reprice();
      final cents = cart.dvaAmounts.where((part) => identical(part.dva, dva)).firstOrNull?.cents ?? 0;
      info = 'DVA de ${formatCents(cents)} lançado. Verba da loja no mês: ${formatCents(((data['remaining']! as num) * 100).round())}.';
      logger?.info('Desconto DVA lançado', fields: {'scope': productId == null ? 'sale' : 'item', 'discount_cents': cents, 'user_code': user.code});
      return true;
    } on ApiException catch (error) {
      notice = ErrorDisplay.fromCode(_offline(error.code) ? 'FA465' : error.code, traceId: error.traceId);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Tira o DVA do produto ou, sem [productId], o da nota; a verba volta para a loja.
  void removeDva(String? productId) {
    final dva = cart.dvaOf(productId);
    if (dva == null || paying) return;
    cart.dvas.remove(dva);
    reprice();
    notice = null;
    info = 'DVA retirado da venda.';
    notifyListeners();
  }

  /// O DVA sai com o produto que saiu da venda (ou entrou no PBM); o da nota sai quando os produtos ou
  /// as quantidades mudam, porque o preço do concorrente era para a compra de antes. O que saiu volta
  /// para a loja; sem internet, a central libera sozinha em 2 horas.
  void _checkDvas() {
    if (cart.dvas.isNotEmpty) {
      final whole = cart.dvaOf(null);
      cart.dvas.removeWhere((dva) => dva.wholeSale ? dva.contents != cart.dvaContents : cart.dvaQuantityOf(dva.productId!) == 0);
      if (whole != null && cart.dvaOf(null) == null && !cart.isEmpty) {
        info = 'Os produtos mudaram e o DVA da nota saiu da venda: lance de novo.';
      }
    }
    final current = {for (final dva in cart.dvas) dva.reservationId};
    final gone = _dvaHeld.difference(current).toList();
    _dvaHeld
      ..removeAll(gone)
      ..addAll(current);
    if (gone.isEmpty) return;
    unawaited(dvaRelease?.call(gone).catchError((Object error) {
      logger?.warn('Reserva de DVA não liberada', fields: {'error': '$error'});
    }));
  }

  /// Pergunta à central os cupons que o cliente ganhou com a última venda e põe os papéis nela. Só com
  /// cliente e com cupom por compras na loja. Sem resposta em poucos segundos, segue: a reimpressão
  /// pergunta de novo.
  Future<void> _loadEarned({required DateTime soldAt}) async {
    final ask = _earnedPending;
    final sale = lastSale;
    if (ask == null || sale == null || sale.saleId != ask.saleId) return;
    try {
      final data = await couponAward!(ask.saleId, ask.customerId, ask.items).timeout(const Duration(seconds: 6));
      final coupons = [for (final coupon in data) EarnedCoupon.fromJson(coupon)];
      _earnedPending = null;
      if (coupons.isEmpty) return;
      lastSale = sale.withEarned([
        for (final coupon in coupons) buildCouponReceipt(coupon: coupon, fiscal: database.fiscal, saleCode: sale.code, soldAt: soldAt),
      ]);
      info = '${info ?? ''} O cliente ganhou o cupom ${coupons.map((coupon) => coupon.name).join(' e ')}: entregue o papel.'.trim();
    } on Object catch (error) {
      logger?.warn('Cupons da venda não consultados', fields: {'error': error is ApiException ? error.code : '${error.runtimeType}'});
    }
  }

  /// A pergunta desta venda, montada antes de limpar o carrinho; nula quando não há o que perguntar.
  ({String saleId, String customerId, List<Map<String, Object?>> items})? _earnedAsk(String saleId) {
    final customer = cart.customer;
    if (couponAward == null || customer == null || database.fiscal?['coupon_award'] != true) return null;
    return (
      saleId: saleId,
      customerId: customer.id,
      items: [for (final line in cart.lines) {'productId': line.product.id, 'total': line.totalCents / 100}],
    );
  }

  /// Última venda cuja pergunta ficou sem resposta (sem internet na hora).
  ({String saleId, String customerId, List<Map<String, Object?>> items})? _earnedPending;

  /// Cupom antigo digitado no caixa: vale se algum desconto de cupom passar a valer; senão, FA832.
  bool applyCoupon(String code) {
    final value = code.trim().toUpperCase();
    cart.coupon = value.isEmpty ? null : value;
    reprice();
    if (value.isNotEmpty && !cart.lines.any((line) => line.autoApplied.any((applied) => applied.kind == 'coupon'))) {
      cart.coupon = null;
      reprice();
      _fail('FA832');
      return false;
    }
    notice = null;
    notifyListeners();
    return true;
  }

  void reprice() {
    final before = cart.totalCents;
    for (final line in cart.lines) {
      // A taxa de entrega fica com o valor da entrega.
      if (line.deliveryFee) continue;
      final current = database.saleProductById(line.product.id);
      if (current?.priceCents != null) line.unitPriceCents = current!.priceCents!;
      final rate = line.discountRate;
      if (rate != null) line.manualDiscountCents = math.min(line.grossCents, (line.grossCents * rate).round());
    }
    _checkPbm();
    applyAutoDiscounts();
    // Conta dividida: o que as pessoas já pagaram fica; as partes que faltam se refazem sobre o saldo.
    if (cart.totalCents != before && cart.payments.isNotEmpty && cart.splitCount == null) {
      _clearPayments();
      info = 'O total mudou: refaça o pagamento.';
    }
  }

  /// Lista dos orçamentos pendentes da loja; sem internet, FA890.
  Future<List<Map<String, dynamic>>?> pendingQuotes() async {
    final lookup = openQuotes;
    if (lookup == null) {
      _fail('FA890');
      return null;
    }
    try {
      return await lookup();
    } on ApiException catch (error) {
      _fail(const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA890' : error.code);
      return null;
    }
  }

  /// Puxa o orçamento (plaquinha ou código do cupom) para a venda: vendedor, cliente e itens com o
  /// preço de agora e o desconto do orçamento na mesma fração (com a liberação que veio). Item sem
  /// estoque ou fora deste terminal fica de fora, com aviso; controlado abre a receita, um por vez.
  Future<bool> loadQuote(String key) => loadQuotes([key]);

  /// Puxa um ou mais orçamentos para a mesma venda. Cada item fica com o vendedor e o orçamento de
  /// origem; o vendedor da venda é o do primeiro, e o cliente, o do primeiro que tiver cliente. Item
  /// sem estoque: vale a liberação feita no orçamento; sem ela, quem tem a permissão libera ao puxar,
  /// e os outros esperam a liberação antes do pagamento.
  Future<bool> loadQuotes(List<String> keys) async {
    final lookup = findQuote;
    final current = operator;
    if (quoteMode || current == null || session == null || busy) return false;
    if (!cart.isEmpty) {
      _fail('FA889');
      return false;
    }
    if (lookup == null) {
      _fail('FA890');
      return false;
    }
    busy = true;
    notice = null;
    info = null;
    results = const [];
    notifyListeners();
    final quotes = <Map<String, dynamic>>[];
    try {
      final seen = <String>{};
      for (final key in keys) {
        final found = await lookup(key.trim());
        if (seen.add(found['id'] as String)) quotes.add(found);
      }
      if (quotes.isEmpty) return false;
      // Pedido separado vai sozinho para a venda, sem conferir de novo e travado.
      final separated = quotes.any((quote) => quote['separated'] == true);
      if (separated && quotes.length > 1) {
        _fail('FA900');
        return false;
      }
      final skipped = <String>[];
      // Controlados cuja receita do orçamento não vale mais (o caixa pede de novo).
      final redo = <String>[];
      final quoteDiscounts = <CartLine, double>{};
      final first = quotes.first;
      final firstSeller = first['seller_id'] as String?;
      cart.seller = firstSeller == null ? null : database.userById(firstSeller);
      cart.quoteId = first['id'] as String;
      cart.quoteCode = [for (final quote in quotes) quote['code'] as String].join(', ');
      final merged = quotes.length > 1;
      final now = _clock();
      for (final data in quotes) {
      final seller = data['seller_id'] == null ? null : database.userById(data['seller_id'] as String);
      for (final item in ((data['items'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
        final found = database.saleProductById(item['product_id'] as String);
        // A taxa de entrega vem com o valor combinado, mesmo sem preço no cadastro.
        final product = found != null && found.priceCents == null && found.id == database.deliveryFeeProductId
            ? found.withPrice((((item['unit_price'] as num?) ?? 0) * 100).round())
            : found;
        final quantity = ((item['quantity'] as num) * 1000).round();
        if (product == null) {
          skipped.add('item ${item['line']}, que não está neste terminal');
          continue;
        }
        if (product.priceCents == null) {
          skipped.add('${product.name}, sem preço');
          continue;
        }
        if (!product.sellable) {
          skipped.add('${product.name}, que não é vendido no caixa');
          continue;
        }
        // Sem estoque: a liberação do orçamento vale; sem ela, quem tem a permissão libera agora e os
        // outros liberam antes de pagar.
        final short = _stockShort(product, quantity);
        final quoted = item['zero_stock_release'] as Map<String, dynamic>?;
        final discount = (item['discount'] as num?) ?? 0;
        final line = cart.add(product, quantityMilli: quantity, merge: false);
        line.quoteId = data['id'] as String;
        line.sellerId = seller?.id ?? data['seller_id'] as String?;
        if (merged) line.sellerName = seller?.name;
        // Receita lançada no orçamento: vale enquanto estiver no prazo e o lote tiver saldo.
        final quotedControlled = item['controlled'];
        if (product.controlledClass != null && quotedControlled is Map) {
          final restored = _quotedRelease(product, quotedControlled.cast<String, dynamic>(), item['batch_id'] as String?, quantity, now);
          if (restored == null) {
            redo.add(product.name);
          } else {
            line.controlled = restored;
          }
        }
        if (short && quoted != null) {
          final supervisorId = quoted['supervisor_id'] as String;
          line.zeroStockRelease = (
            supervisorId: supervisorId,
            supervisorName: database.userById(supervisorId)?.name ?? 'supervisor',
            minutesOffline: null,
            stockMilli: quoted['stock'] == null ? null : ((quoted['stock'] as num) * 1000).round(),
          );
        } else if (short && !stockReleaseAlwaysAsks && current.can('sales.zero_stock_release')) {
          line.zeroStockRelease = (
            supervisorId: current.id,
            supervisorName: current.name,
            minutesOffline: _offlineMinutes,
            stockMilli: product.stockMilli,
          );
        } else if (short) {
          line.needsStockRelease = true;
        }
        if (discount > 0) {
          // O desconto do orçamento (na mesma fração, com o preço de agora) inclui os automáticos:
          // o manual é o que passa deles.
          final gross = (item['quantity'] as num) * (item['unit_price'] as num);
          if (gross > 0) quoteDiscounts[line] = discount / gross;
          final release = item['release'] as Map<String, dynamic>?;
          if (release != null) {
            final supervisorId = release['supervisor_id'] as String;
            line.release = (
              supervisorId: supervisorId,
              supervisorName: database.userById(supervisorId)?.name ?? 'supervisor',
              reason: release['reason'] as String,
            );
          }
        }
      }
      }
      reprice();
      for (final entry in quoteDiscounts.entries) {
        final manual = (entry.key.grossCents * entry.value).round() - entry.key.autoDiscountCents;
        entry.key.setDiscount(manual > 0 ? math.min(manual, entry.key.grossCents) : 0);
      }
      // Sem liberação, o desconto do orçamento fica no que o operador pode dar sozinho.
      for (final line in cart.lines) {
        if (line.manualDiscountCents == 0 || line.release != null) continue;
        if (checkDiscount(line: line, discountCents: line.manualDiscountCents, operator: current, now: now) == DiscountNeed.none) continue;
        final limit = discountLimitBp(current) ?? 10000;
        final rule = current.can('sales.discount_override') ? 10000 : (line.product.maxDiscountAt(now) ?? 10000);
        line.setDiscount((line.grossCents * math.min(limit, rule) / 10000).floor());
      }
      // O cliente do primeiro orçamento (na ordem escolhida) que tiver cliente.
      final customerId = quotes.map((quote) => quote['customer_id'] as String?).whereType<String>().firstOrNull;
      final service = customers;
      if (customerId != null && service != null) {
        try {
          final customer = await service.select(customerId);
          cart.customer = SaleCustomer.fromData(customerId, customer);
          reprice();
        } on ApiException {
          skipped.add('o cliente (identifique de novo)');
        }
      }
      final orders = [for (final quote in quotes) if (quote['source'] == 'flow') flowOrderText(quote)];
      cart.orderNote = orders.isEmpty ? null : orders.join('\n');
      // Pedido de entrega de canal: a venda já sai como entrega, com o endereço e o contato do pedido
      // (o caixa ajusta a forma e o pagamento no F5). Retirada fica como venda de balcão.
      final channelDelivery = quotes
          .where((quote) => quote['source'] != null && quote['source'] != 'pdv' && quote['fulfillment'] == 'delivery')
          .firstOrNull;
      final channelAddress = '${channelDelivery?['delivery_address'] ?? ''}'.trim();
      if (channelDelivery != null && channelAddress.length >= 5) {
        cart.delivery = SaleDelivery(
          address: channelAddress,
          contactName: channelDelivery['contact_name'] as String?,
          phone: channelDelivery['contact_phone'] as String?,
          note: channelDelivery['customer_note'] as String?,
        );
      }
      // Entrega do orçamento (a do primeiro que tiver): forma, taxa e pagamento combinado. A taxa
      // volta com o valor combinado (não o do cadastro).
      final quoteDelivery = quotes.map((quote) => quote['delivery']).whereType<Map<String, dynamic>>().firstOrNull;
      if (quoteDelivery != null && cart.orderNote == null) {
        final delivery = SaleDelivery.fromJson(quoteDelivery);
        final feeProduct = database.deliveryFeeProductId;
        for (final line in cart.lines) {
          if (line.product.id == feeProduct) {
            line.deliveryFee = true;
            line.unitPriceCents = delivery.feeCents;
          }
        }
        cart.delivery = delivery;
        applyAutoDiscounts();
      }
      // Conferência: todo item do orçamento é conferido pela leitura (serviço e taxa de entrega não).
      final feeProduct = database.deliveryFeeProductId;
      if (!separated) {
        for (final line in cart.lines) {
          if (!line.product.isService && line.product.id != feeProduct) line.checkedMilli = 0;
        }
      }
      cart.checkout = cart.lines.any((line) => line.checkedMilli != null);
      cart.locked = separated;
      final lockedDelivery = cart.delivery;
      if (separated && lockedDelivery != null) {
        bool filled(String? value) => (value ?? '').trim().isNotEmpty;
        cart.lockedDelivery.addAll([
          'address',
          if (filled(lockedDelivery.contactName)) 'contact',
          if (filled(lockedDelivery.phone)) 'phone',
          if (filled(lockedDelivery.note)) 'note',
        ]);
      }
      final waiting = linesNeedingStockRelease.length;
      info = '${merged ? 'Orçamentos' : 'Orçamento'} ${cart.quoteCode} ${merged ? 'carregados' : 'carregado'}.'
          '${cart.checkout ? ' Confira os itens pela leitura do código de barras.' : ''}'
          '${separated ? ' Pedido separado: ${cart.delivery != null ? 'finalize pela entrega (F5).' : 'itens travados.'}' : ''}'
          '${skipped.isEmpty ? '' : ' Ficou de fora: ${skipped.join('; ')}.'}'
          '${redo.isEmpty ? '' : ' Receita do orçamento vencida ou lote sem saldo, lance de novo: ${redo.join('; ')}.'}'
          '${waiting == 0 ? '' : ' $waiting ${waiting == 1 ? 'item sem estoque precisa' : 'itens sem estoque precisam'} de liberação.'}';
      logger?.info('Orçamento puxado no caixa', fields: {'quotes': quotes.length, 'skipped': skipped.length, 'waiting_release': waiting});
      return true;
    } on ApiException catch (error) {
      cart.clear();
      notice = ErrorDisplay.fromCode(const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA890' : error.code, traceId: error.traceId);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Entrega: em qualquer tela de venda (caixa, autoatendimento e orçamento), com itens na venda.
  /// Pedido de entrega do Flow já vem marcado; o caixa pode ajustar (a entrega fica só no Suri).
  bool get canDeliver => (quoteMode || session != null) && !cart.isEmpty && !paying && (!cart.locked || cart.delivery != null);

  /// Separação concluída no caixa (turno aberto e venda vazia): o pedido vai direto para a venda.
  bool get canLaunchSeparated => !quoteMode && operator != null && session != null && cart.isEmpty && !busy;

  /// Venda de pedido separado com entrega: finaliza pela tela da entrega (F5).
  bool get finishesByDelivery => cart.locked && cart.delivery != null;

  /// Total da venda sem a taxa de entrega (para conferir a forma combinada com a taxa nova).
  int get totalWithoutDeliveryFeeCents =>
      cart.totalCents - cart.lines.where((l) => l.deliveryFee).fold(0, (sum, l) => sum + l.totalCents);

  /// Marca a venda para entrega (só o endereço e o contato; mantém a forma, a taxa e o pagamento).
  bool setDelivery({required String address, String contactName = '', String phone = '', String note = ''}) {
    final current = cart.delivery;
    return applyDelivery(SaleDelivery(
      address: address,
      contactName: contactName,
      phone: phone,
      note: note,
      reference: current?.reference,
      mode: current?.mode ?? 'normal',
      scheduledFor: current?.scheduledFor,
      feeCents: current?.feeCents ?? 0,
      feeSource: current?.feeSource,
      onDelivery: current?.onDelivery ?? false,
      planned: current?.planned ?? const [],
      changeForCents: current?.changeForCents,
    ));
  }

  /// Marca a venda para entrega, com a forma, a taxa (lançada como o produto da taxa) e o pagamento
  /// combinado. Endereço com 5 a 500 letras; telefone com DDD, se informado; contato até 120,
  /// observação até 500 e referência até 200. Agendada precisa da data e hora. Pagar na entrega: a
  /// forma combinada (dinheiro, cartão e PIX) fecha o total com a taxa, e o troco para cobre o dinheiro.
  bool applyDelivery(SaleDelivery delivery) {
    if (!canDeliver) return false;
    // Pedido separado: o que veio preenchido do pedido fica como veio.
    final before = cart.delivery;
    if (cart.locked && before != null) {
      String norm(String? value) => (value ?? '').trim().replaceAll(RegExp(r'\s+'), ' ');
      final changed = (cart.lockedDelivery.contains('address') && norm(delivery.address) != norm(before.address)) ||
          (cart.lockedDelivery.contains('contact') && norm(delivery.contactName) != norm(before.contactName)) ||
          (cart.lockedDelivery.contains('phone') &&
              (delivery.phone ?? '').replaceAll(RegExp(r'\D'), '') != (before.phone ?? '').replaceAll(RegExp(r'\D'), '')) ||
          (cart.lockedDelivery.contains('note') && norm(delivery.note) != norm(before.note));
      if (changed) {
        _fail('FA900');
        return false;
      }
    }
    String? clean(String? value) {
      final text = (value ?? '').trim().replaceAll(RegExp(r'\s+'), ' ');
      return text.isEmpty ? null : text;
    }

    final where = clean(delivery.address);
    final who = clean(delivery.contactName);
    final obs = clean(delivery.note);
    final ref = clean(delivery.reference);
    final digits = (delivery.phone ?? '').replaceAll(RegExp(r'\D'), '');
    if (where == null || where.length < 5 || where.length > 500 || (who?.length ?? 0) > 120 || (obs?.length ?? 0) > 500 ||
        (ref?.length ?? 0) > 200 || (digits.isNotEmpty && !RegExp(r'^\d{10,11}$').hasMatch(digits)) ||
        !deliveryModes.containsKey(delivery.mode) || (delivery.mode == 'scheduled') != (delivery.scheduledFor != null) ||
        delivery.feeCents < 0) {
      _fail('FA667');
      return false;
    }
    final feeProduct = delivery.feeCents > 0 ? database.deliveryFeeProductId : null;
    final feeLine = feeProduct == null ? null : database.saleProductById(feeProduct);
    if (delivery.feeCents > 0 && feeLine == null) {
      _fail('FA682');
      return false;
    }
    if (delivery.onDelivery) {
      final total = totalWithoutDeliveryFeeCents + delivery.feeCents;
      if (delivery.planned.isEmpty || delivery.planned.any((p) => !deliveryMethods.contains(p.method) || p.cents <= 0) ||
          delivery.plannedCents != total ||
          (delivery.changeForCents != null && delivery.changeForCents! < delivery.plannedCashCents)) {
        _fail('FA683');
        return false;
      }
    }
    // A taxa sai e entra de novo com o valor combinado (também a que tiver entrado à mão antes).
    cart.lines.removeWhere((line) => line.deliveryFee || line.product.id == database.deliveryFeeProductId);
    if (feeLine != null) {
      // A taxa entra pelo valor combinado, mesmo com o produto da taxa sem preço no cadastro.
      final line = cart.add(feeLine.withPrice(delivery.feeCents), quantityMilli: 1000, merge: false);
      line.deliveryFee = true;
      line.unitPriceCents = delivery.feeCents;
    }
    cart.delivery = SaleDelivery(
      address: where,
      reference: ref,
      contactName: who,
      phone: digits.isEmpty ? null : digits,
      note: obs,
      mode: delivery.mode,
      scheduledFor: delivery.scheduledFor,
      feeCents: delivery.feeCents,
      feeSource: delivery.feeCents > 0 ? delivery.feeSource ?? 'manual' : null,
      onDelivery: delivery.onDelivery,
      planned: delivery.onDelivery ? delivery.planned : const [],
      changeForCents: delivery.onDelivery && delivery.plannedCashCents > 0 ? delivery.changeForCents : null,
    );
    applyAutoDiscounts();
    notice = null;
    notifyListeners();
    return true;
  }

  void clearDelivery() {
    if (cart.locked) return _fail('FA900');
    cart.delivery = null;
    cart.lines.removeWhere((line) => line.deliveryFee);
    applyAutoDiscounts();
    notifyListeners();
  }

  /// Taxa de entrega pelo Flow: o valor da venda (sem a taxa), à vista ou a prazo, a forma e o
  /// endereço. Espera até 60 s; sem resposta, recusa ou sem ligação, devolve o código para a tela pedir
  /// a taxa digitada.
  Future<({int? cents, String? code})> quoteDeliveryFee({
    required String mode,
    required String address,
    DateTime? scheduledFor,
    bool term = false,
  }) async {
    final quote = deliveryFeeQuote;
    if (quote == null) return (cents: null, code: 'FA684');
    try {
      final json = await quote({
        'total': (totalWithoutDeliveryFeeCents / 100).toStringAsFixed(2),
        'paymentType': term ? 'term' : 'cash',
        'mode': mode,
        'address': address.trim(),
        'scheduledFor': scheduledFor?.toUtc().toIso8601String(),
      }).timeout(const Duration(seconds: 60));
      final fee = json['fee'];
      final text = fee is num ? fee.toStringAsFixed(2) : '${fee ?? ''}';
      if (!RegExp(r'^\d{1,6}(\.\d{1,2})?$').hasMatch(text)) return (cents: null, code: 'FA684');
      return (cents: (double.parse(text) * 100).round(), code: null);
    } on TimeoutException {
      return (cents: null, code: 'FA684');
    } on ApiException catch (error) {
      return (cents: null, code: error.code == 'FA670' ? 'FA670' : 'FA684');
    }
  }

  /// O botão da retaguarda aparece quando há alguém identificado: o operador no caixa, o vendedor
  /// no orçamento.
  bool get canOpenWeb => webUrl != null && openBrowser != null && actor != null;
  bool _openingWeb = false;

  /// Endereço da retaguarda já recebido da central (não muda enquanto o PDV está aberto).
  Uri? _webAddress;

  /// Só abre a retaguarda no navegador (botão Retaguarda ou Ctrl+W), na tela de entrada da web: a
  /// pessoa entra com o próprio login. Não mexe na venda em andamento. Sem internet, FA263; central
  /// sem o endereço ou navegador que não abre, FA262.
  Future<void> openWeb() async {
    final user = actor;
    final fetch = webUrl;
    final open = openBrowser;
    if (user == null || fetch == null || open == null || _openingWeb) return;
    _openingWeb = true;
    try {
      final url = _webAddress ?? Uri.tryParse(await fetch());
      if (url == null || !const {'https', 'http'}.contains(url.scheme) || url.host.isEmpty) {
        logger?.warn('Central devolveu um endereço da retaguarda inválido');
        _fail('FA262');
        return;
      }
      _webAddress = url;
      if (!await open(url)) {
        logger?.warn('Navegador não abriu a retaguarda', fields: {'user_code': user.code});
        _fail('FA262');
        return;
      }
      logger?.info('Retaguarda aberta pelo PDV', fields: {'user_code': user.code});
      notice = null;
      info = 'Retaguarda aberta no navegador.';
      notifyListeners();
    } on TimeoutException {
      _fail('FA263');
    } on ApiException catch (error) {
      // Sem internet, FA263; o resto (central antiga sem o endereço, por exemplo), FA262.
      _fail(const {'FA001', 'FA008'}.contains(error.code) ? 'FA263' : 'FA262');
    } finally {
      _openingWeb = false;
    }
  }

  static const updatePermission = 'pdv.update';

  /// Botão "Atualizar o PDV": só quem tem a permissão (configurada em Perfis), fora do autoatendimento.
  bool get canUpdatePdv => updater != null && screen != 'self_service' && can(updatePermission);

  /// Venda em andamento: a atualização fecha o PDV, então espera a venda acabar.
  bool get saleInProgress => !cart.isEmpty || paying || pendingControlled != null;

  bool _updatingPdv = false;
  bool get updatingPdv => _updatingPdv;

  /// Motivo para não atualizar agora (código do catálogo), ou null quando pode.
  String? get updateBlockedCode {
    if (!canUpdatePdv) return 'FA287';
    if (saleInProgress) return 'FA284';
    if (!updater!.canApplyHere) return 'FA285';
    return null;
  }

  /// Busca na hora a versão liberada para o terminal e baixa. Devolve o resultado; nos bloqueios e
  /// na falha, o aviso fica em [notice].
  Future<UpdateCheck?> checkPdvUpdate() async {
    final blocked = updateBlockedCode;
    if (blocked != null) {
      _fail(blocked);
      return null;
    }
    if (_updatingPdv) return null;
    _updatingPdv = true;
    notice = null;
    notifyListeners();
    try {
      final result = await updater!.checkNow();
      if (result == UpdateCheck.failed) _fail('FA286');
      return result;
    } finally {
      _updatingPdv = false;
      notifyListeners();
    }
  }

  /// Instala agora a versão baixada (o PDV fecha e abre de novo). Confere os bloqueios outra vez.
  Future<void> applyPdvUpdate() async {
    final blocked = updateBlockedCode;
    if (blocked != null) {
      _fail(blocked);
      return;
    }
    logger?.info('Atualização do PDV pedida no caixa', fields: {
      'user_code': actor?.code,
      'version': updater!.readyVersion.value,
    });
    try {
      await updater!.applyNow();
    } on PlatformException catch (error) {
      // Só no Android: a instalação do aparelho não abriu; o PDV continua aberto.
      logger?.error('A instalação do Android não abriu', errorCode: 'FA399', error: error);
      _fail('FA399');
    }
  }

  static const purchaseRequestPermission = 'purchases.request';

  /// Quem está no terminal lança anotações de compra e encomendas (a central confere de novo).
  bool get canRequestPurchase => screen != 'self_service' && (actor?.can(purchaseRequestPermission) ?? false);

  /// Lança uma anotação de compra ou, com [customerOrder], uma encomenda do cliente da venda, com a
  /// quantidade na unidade do estoque. Vai para a fila de envio: funciona sem internet e sobe sozinha.
  /// Não mexe na venda em andamento. Devolve o código do erro, ou null quando lançou.
  String? launchPurchaseRequest({required SaleProduct product, required bool customerOrder, int? quantityMilli, String? note}) {
    final user = actor;
    if (user == null || !user.can(purchaseRequestPermission)) return 'FA002';
    final customer = cart.customer;
    final text = note?.trim() ?? '';
    if (customerOrder && customer == null) return 'FA264';
    if (!const {'resale', 'fixed_asset'}.contains(product.kind)) return 'FA970';
    if (text.length > 300 || (customerOrder && (quantityMilli == null || quantityMilli <= 0 || quantityMilli > 9999999000))) return 'FA258';
    database.enqueue('purchase_request', {
      'id': const Uuid().v7(),
      'kind': customerOrder ? 'customer_order' : 'note',
      'product_id': product.id,
      'quantity': customerOrder ? quantityMilli! / 1000 : null,
      'customer_id': customerOrder ? customer!.id : null,
      'note': text.isEmpty ? null : text,
      'user_id': user.id,
    }, now: _clock());
    logger?.info(customerOrder ? 'Encomenda lançada no PDV' : 'Anotação de compra lançada no PDV', fields: {'user_code': user.code, 'product_code': product.code});
    onSaleSaved?.call();
    return null;
  }

  /// Lançadas neste terminal que ainda não subiram, com o nome do produto e do cliente que o terminal tem.
  List<({String id, bool customerOrder, String product, String? customer, int? quantityMilli, String? note})> get unsentPurchaseRequests => [
    for (final item in database.unsentPurchaseRequests())
      (
        id: item['id'] as String,
        customerOrder: item['kind'] == 'customer_order',
        product: '${database.productDetails(item['product_id'] as String)?['name'] ?? 'Produto'}',
        customer: item['customer_id'] == null ? null : '${database.customerById(item['customer_id'] as String)?['name'] ?? 'Cliente'}',
        quantityMilli: item['quantity'] == null ? null : ((item['quantity'] as num) * 1000).round(),
        note: item['note'] as String?,
      ),
  ];

  /// Pendentes da loja (com internet). Devolve os dados ou o código do erro (sem internet, FA984).
  Future<({Map<String, dynamic>? data, String? code})> loadPurchaseRequests() async {
    final fetch = fetchPurchaseRequests;
    final user = actor;
    if (fetch == null || user == null) return (data: null, code: 'FA984');
    try {
      return (data: await fetch(user.id), code: null);
    } on TimeoutException {
      return (data: null, code: 'FA984');
    } on ApiException catch (error) {
      return (data: null, code: const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code);
    }
  }

  /// Marca a encomenda como entregue ao cliente (com internet). Devolve o código do erro, ou null.
  Future<String?> deliverRequest(String requestId) async {
    final send = deliverPurchaseRequest;
    final user = actor;
    if (send == null || user == null) return 'FA984';
    try {
      await send(requestId, user.id);
      logger?.info('Encomenda entregue ao cliente no PDV', fields: {'user_code': user.code});
      return null;
    } on TimeoutException {
      return 'FA984';
    } on ApiException catch (error) {
      return const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code;
    }
  }

  /// Entregas da loja para a tela de controle (com internet). Devolve os dados ou o código do erro
  /// (sem internet, FA984).
  Future<({Map<String, dynamic>? data, String? code})> loadDeliveries() async {
    final fetch = fetchDeliveries;
    if (fetch == null) return (data: null, code: 'FA984');
    try {
      return (data: await fetch(), code: null);
    } on ApiException catch (error) {
      return (data: null, code: const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code);
    }
  }

  /// A entrega está com outro caixa: presa a outro turno, ou a venda é de outro caixa com o turno
  /// aberto (só ele baixa enquanto estiver aberto).
  bool deliveryWithOtherCashier(Map<String, dynamic> item) {
    final open = session;
    if (deliveryIsMine(item)) return false;
    if (item['settle_session_id'] != null) return true;
    return item['sale_session_open'] == true && item['sale_session_id'] != open?.id;
  }

  /// Corrige o endereço da entrega que o mapa do Flow não achou: manda a linha nova (no formato do
  /// mapa) e a referência. Devolve como terminou (sent ou already_assigned) ou o código do erro.
  Future<({String? outcome, String? code})> fixDeliveryAddress(Map<String, dynamic> item, {required String address, String? reference}) async {
    final send = correctDeliveryAddress;
    final user = operator;
    if (send == null) return (outcome: null, code: 'FA984');
    if (user == null) return (outcome: null, code: 'FA686');
    try {
      final answer = await send(item['id'] as String, user.id, address, reference);
      logger?.info('Endereço da entrega corrigido no Flow', fields: {'sale_code': item['sale_code'], 'outcome': answer['outcome']});
      return (outcome: answer['outcome'] as String?, code: null);
    } on ApiException catch (error) {
      final code = const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code;
      logger?.warn('Correção do endereço da entrega recusada', fields: {'sale_code': item['sale_code'], 'error_code': code});
      return (outcome: null, code: code);
    }
  }

  /// Pode baixar sem pedir à central: já presa a este turno, ou a venda é deste turno (aberto).
  bool deliveryIsMine(Map<String, dynamic> item) {
    final open = session;
    if (open == null) return false;
    return item['settle_session_id'] == open.id || (item['settle_session_id'] == null && item['sale_session_id'] == open.id);
  }

  /// Baixa da entrega: o que o entregador trouxe, por forma (soma o valor a receber). Inicia a baixa
  /// na central quando a entrega não é deste turno (precisa de internet); a conclusão sobe pela
  /// sincronização. O troco volta para a gaveta junto. Devolve null quando gravou, ou o código.
  Future<String?> settleDelivery(Map<String, dynamic> item, List<({PaymentMethod method, int cents})> receipts) async {
    final open = session;
    final current = operator;
    if (open == null || current == null) return 'FA686';
    final deliveryId = item['id'] as String;
    // Já baixada (na central ou aqui, antes de subir).
    if (item['settled_at'] != null || database.deliverySettledHere(deliveryId)) return 'FA687';
    if (deliveryWithOtherCashier(item)) return 'FA685';
    int cents(Object? value) => value == null ? 0 : ((value as num) * 100).round();
    final due = cents(item['due']);
    if (receipts.isEmpty || receipts.any((r) => !deliveryMethods.contains(r.method) || r.cents <= 0) ||
        receipts.fold(0, (sum, r) => sum + r.cents) != due) {
      return 'FA689';
    }
    if (!deliveryIsMine(item)) {
      final claim = claimDelivery;
      if (claim == null) return 'FA984';
      try {
        await claim(deliveryId, open.id);
      } on ApiException catch (error) {
        return const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code;
      }
    }
    final now = _clock();
    database.enqueue('delivery_settlement', {
      'sale_delivery_id': deliveryId,
      'cash_session_id': open.id,
      'operator_id': current.id,
      'settled_at': now.toUtc().toIso8601String(),
      'receipts': [
        for (final r in receipts) {'method': r.method.code, 'amount': (r.cents / 100).toStringAsFixed(2)},
      ],
    }, now: now);
    // A gaveta: o troco volta e entra o que foi recebido.
    database.addDeliveryCash(open.id, kind: 'change_back', cents: cents(item['change_out']), deliveryId: deliveryId);
    for (final r in receipts) {
      database.addDeliveryCash(open.id, kind: 'receipt', method: r.method.code, cents: r.cents, deliveryId: deliveryId);
    }
    logger?.info('Entrega baixada no caixa', fields: {'sale_code': item['sale_code'], 'methods': receipts.length, 'changed': receipts.length != (item['planned'] as List? ?? const []).length});
    onSaleSaved?.call();
    notifyListeners();
    return null;
  }

  /// Pagar na entrega: a venda fecha com a forma combinada (ela vai na nota) e o entregador recebe.
  Future<void> finishOnDelivery() async {
    final delivery = cart.delivery;
    if (delivery == null || !delivery.onDelivery || quoteMode) return;
    // O total mudou depois de marcar a entrega (item novo, desconto automático): com uma forma só,
    // ela acompanha o total; com mais de uma, o caixa ajusta na entrega (F5).
    final single = delivery.planned.length == 1 ? delivery.planned.single : null;
    if (delivery.plannedCents != cart.totalCents && single != null) {
      final cash = single.method == PaymentMethod.cash ? cart.totalCents : 0;
      final changeFor = delivery.changeForCents;
      cart.delivery = SaleDelivery(
        address: delivery.address,
        reference: delivery.reference,
        contactName: delivery.contactName,
        phone: delivery.phone,
        note: delivery.note,
        mode: delivery.mode,
        scheduledFor: delivery.scheduledFor,
        feeCents: delivery.feeCents,
        feeSource: delivery.feeSource,
        onDelivery: true,
        planned: [(method: single.method, cents: cart.totalCents)],
        changeForCents: cash > 0 && changeFor != null && changeFor >= cash ? changeFor : null,
      );
    }
    final current = cart.delivery!;
    if (current.plannedCents != cart.totalCents) {
      _fail('FA683');
      return;
    }
    cart.payments
      ..clear()
      ..addAll([for (final p in current.planned) Payment(method: p.method, amountCents: p.cents)]);
    await finish();
  }

  /// Resumo do pedido do Flow para o caixa: entrega ou retirada, se já foi pago, contato e observação.
  static String flowOrderText(Map<String, dynamic> quote) {
    final phone = '${quote['contact_phone'] ?? ''}';
    final match = RegExp(r'^(\d{2})(\d{4,5})(\d{4})$').firstMatch(phone);
    final contact = [
      if (quote['contact_name'] != null) quote['contact_name'] as String,
      if (match != null) '(${match[1]}) ${match[2]}-${match[3]}',
    ].join(', ');
    return [
      'Pedido do Flow ${quote['code']}',
      quote['fulfillment'] == 'delivery' ? 'entregar em ${quote['delivery_address']}' : 'retirada na loja',
      quote['prepaid'] == true ? 'já pago no Flow' : 'pagamento na loja ou na entrega',
      if (contact.isNotEmpty) contact,
      if (quote['customer_note'] != null) 'obs.: ${quote['customer_note']}',
    ].join(' · ');
  }

  /// Itens controlados que ainda não têm a receita (nem a liberação pendente).
  List<CartLine> get controlledWithoutRelease =>
      [for (final line in cart.lines) if (line.product.controlledClass != null && line.controlled == null) line];

  /// Próximo controlado sem receita; sem nenhum, segue para o pagamento se foi pedido.
  void _nextControlled() {
    final next = controlledWithoutRelease.firstOrNull;
    pendingControlled = next == null ? null : PendingControlled(line: next);
    if (next == null && _payAfterControlled) {
      _payAfterControlled = false;
      if (!cart.isEmpty) paying = true;
    }
    final quote = _quoteAfterControlled;
    if (next == null && quote != null) {
      _quoteAfterControlled = null;
      // Depois de quem chamou terminar (e liberar o busy).
      if (!cart.isEmpty) scheduleMicrotask(() => finishQuote(cardNumber: quote.cardNumber, printCoupon: quote.printCoupon));
    }
  }

  /// Receita do controlado vinda do orçamento, conferida de novo aqui: no prazo, com o lote ainda com
  /// saldo para a quantidade (liberação sem lote só vale se continua sem lote com saldo). Null: pedir de novo.
  ControlledRelease? _quotedRelease(SaleProduct product, Map<String, dynamic> json, String? batchId, int quantityMilli, DateTime now) {
    final pharmacistId = json['pharmacist_id'];
    if (pharmacistId is! String) return null;
    final batches = controlledBatches(product);
    final batch = batches.where((batch) => batch.id == batchId && batch.availableMilli >= quantityMilli).firstOrNull;
    if (json['status'] == 'pending') {
      // Receita incompleta liberada pelo farmacêutico: o lote precisa continuar com saldo.
      if (batchId != null && batch == null) return null;
      // Sem lote (estoque negativo): só vale se continua sem lote com saldo.
      if (batchId == null && batches.any((batch) => batch.availableMilli >= quantityMilli)) return null;
    }
    return ControlledRelease.fromQuote(
      json,
      batch: batch,
      pharmacist: (id: pharmacistId, name: database.userById(pharmacistId)?.name ?? 'farmacêutico'),
      today: now,
    );
  }

  /// Prescritores do cadastro (nome ou número no conselho), para preencher a receita.
  List<LocalProfessional> searchPrescribers(String term) {
    final found = database.searchProfessionals(term);
    // Os médicos do cliente da venda vêm primeiro.
    final own = {for (final professional in customerPrescribers()) professional.id};
    return [...found.where((p) => own.contains(p.id)), ...found.where((p) => !own.contains(p.id))];
  }

  /// Médicos do cliente da venda (prescritores das receitas dele, o mais recente primeiro).
  List<LocalProfessional> customerPrescribers() {
    final id = cart.customer?.id;
    if (id == null) return const [];
    final ids = database.customerById(id)?['prescribers'];
    return ids is List ? database.professionalsByIds(ids.whereType<String>().toList()) : const [];
  }

  /// Prescritor da receita já está no cadastro (mesmo conselho, número e UF)?
  bool prescriberRegistered(PrescriptionForm form) =>
      database.professionalByRegistration(form.prescriberCouncil, form.prescriberNumber, form.prescriberState) != null;

  /// Cadastro rápido do prescritor digitado na receita. Sobe para a central pela outbox; já
  /// cadastrado devolve o que existe. Campos do prescritor com problema: FA734.
  LocalProfessional? registerPrescriber(PrescriptionForm form, {String? authorizedBy}) {
    final responsible = authorizedBy ?? actor?.id;
    if (responsible == null || (authorizedBy == null && !can('pdv.prescriber_create'))) {
      _fail('FA002');
      return null;
    }
    final errors = prescriptionErrors(form, _clock());
    if (const ['prescriberName', 'prescriberCouncil', 'prescriberNumber', 'prescriberState'].any(errors.containsKey)) {
      _fail('FA734');
      return null;
    }
    final existing = database.professionalByRegistration(form.prescriberCouncil, form.prescriberNumber, form.prescriberState);
    if (existing != null) return existing;
    final saved = database.saveProfessional(
      name: form.prescriberName,
      council: form.prescriberCouncil,
      registration: form.prescriberNumber,
      state: form.prescriberState,
      createdBy: responsible,
      now: _clock(),
    );
    notice = null;
    // Sem dados pessoais do paciente: só o registro do profissional.
    logger?.info('Prescritor cadastrado no caixa', fields: {'council': saved.council, 'state': saved.state});
    notifyListeners();
    return saved;
  }

  /// Receitas completas já lançadas em outros itens desta venda (para reaproveitar).
  List<CartLine> prescriptionSources(PendingControlled pending) => [
    for (final line in cart.lines)
      if (line != pending.line && line.controlled?.form != null) line,
  ];

  /// Lotes do controlado com saldo para esta venda (descontado o que já está nela), FEFO.
  /// Lote vencido não aparece: não pode ser vendido.
  List<ControlledBatch> controlledBatches(SaleProduct product) {
    final now = _clock();
    String two(int value) => value.toString().padLeft(2, '0');
    final today = '${now.year}-${two(now.month)}-${two(now.day)}';
    return [
      for (final batch in database.batchesOf(product.id))
        if (batch.expiresOn.compareTo(today) >= 0)
          ControlledBatch(
            id: batch.id,
            number: batch.number,
            expiresOn: batch.expiresOn,
            availableMilli: batch.quantityMilli - cart.quantityOfBatch(batch.id),
          ),
    ].where((batch) => batch.availableMilli > 0).toList();
  }

  /// Farmacêutico (ou quem tem a permissão) confere com código e PIN.
  Future<LocalUser> _pharmacist(String code, String pin) async {
    final user = await auth.verify(code, pin);
    if (!user.can('controlled.dispense')) throw const PosException('FA985');
    return user;
  }

  /// Nome de quem fica com a receita completa lançada sem PIN (para a tela avisar).
  String controlledResponsibleName(CartLine line) => _controlledResponsible(line).name;

  /// UF da filial do terminal (padrão das UFs da receita).
  String? get branchState {
    final state = ((database.fiscal?['branch'] as Map?)?['state'] as String?)?.trim().toUpperCase();
    return state == null || state.length != 2 ? null : state;
  }

  /// Quem responde pela receita completa lançada sem PIN: o vendedor do item (no orçamento, o da tela).
  LocalUserRef _controlledResponsible(CartLine line) {
    final id = line.sellerId ?? cart.seller?.id ?? actor!.id;
    return (id: id, name: database.userById(id)?.name ?? cart.seller?.name ?? actor?.name ?? 'vendedor');
  }

  /// Nova linha do mesmo item, para outro lote: mesmo preço, desconto, vendedor e orçamento.
  CartLine _splitLine(CartLine line) => CartLine(product: line.product, quantityMilli: 0, unitPriceCents: line.unitPriceCents)
    ..manualDiscountCents = line.manualDiscountCents
    ..discountRate = line.discountRate
    ..discountMode = line.discountMode
    ..release = line.release
    ..sellerId = line.sellerId
    ..sellerName = line.sellerName
    ..quoteId = line.quoteId;

  /// Cadastro do cliente da venda (para preencher o comprador do controlado). Null sem cliente.
  Map<String, Object?>? get saleCustomerData {
    final customer = cart.customer;
    return customer == null ? null : database.customerById(customer.id);
  }

  /// Venda do controlado com receita, comprador e lote. Devolve true quando o item entrou na venda.
  Future<bool> releaseControlled({
    required PrescriptionForm form,
    required String batchId,
    required int quantityMilli,
    String? code,
    String? pin,
  }) async {
    final batch = pendingControlled == null
        ? null
        : controlledBatches(pendingControlled!.product).where((batch) => batch.id == batchId).firstOrNull;
    return releaseControlledBatches(
      form: form,
      allocations: [
        (
          batch: batch ?? ControlledBatch(id: batchId, number: '', expiresOn: '', availableMilli: 0),
          quantityMilli: quantityMilli,
        ),
      ],
      code: code,
      pin: pin,
    );
  }

  /// Libera o controlado com a receita e um ou mais lotes. Com mais de um lote, o item vira uma linha
  /// por lote (a central guarda um lote por item), cada uma com a mesma receita.
  /// Receita completa: sai sem PIN, no nome do vendedor do item. Faltando campo obrigatório: só com o
  /// código e o PIN do farmacêutico (FA288), e a venda fica com os dados do SNGPC pendentes.
  Future<bool> releaseControlledBatches({
    required PrescriptionForm form,
    required List<BatchAllocation> allocations,
    String? code,
    String? pin,
    LocalUser? reducedBy,
  }) async {
    final pending = pendingControlled;
    if (pending == null || actor == null || busy) return false;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      if (allocations.isEmpty || allocations.any((allocation) => allocation.quantityMilli <= 0)) {
        throw const PosException('FA975');
      }
      final today = _clock();
      // Confere a receita antes de pedir o PIN, para o farmacêutico não digitar à toa.
      final errors = prescriptionErrors(form, today);
      // Receita vencida ou com data no futuro não sai, nem com o farmacêutico.
      if (errors.containsKey('date') && form.date != null) throw const PosException('FA987');
      final incomplete = errors.isNotEmpty;
      if (incomplete && (code ?? '').trim().isEmpty) throw const PosException('FA288');
      // Saldo conferido de novo na cópia local; o mesmo lote não entra duas vezes.
      final available = {for (final batch in controlledBatches(pending.product)) batch.id: batch};
      final chosen = <ControlledBatch>[];
      for (final allocation in allocations) {
        final batch = available.remove(allocation.batch.id);
        if (batch == null || batch.availableMilli < allocation.quantityMilli) throw const PosException('FA988');
        chosen.add(batch);
      }
      final line = pending.line;
      final previous = line.quantityMilli;
      final requested = allocations.fold(0, (sum, allocation) => sum + allocation.quantityMilli);
      if (requested < previous && reducedBy == null && itemNeedsRelease(ItemChange.reduce, line)) throw const PosException('FA757');
      final pharmacist = incomplete ? await _pharmacist(code!, pin ?? '') : null;
      final who = pharmacist == null ? _controlledResponsible(line) : (id: pharmacist.id, name: pharmacist.name);
      final reason = 'Receita incompleta: falta ${missingPrescriptionText(errors)}.';
      final index = cart.lines.indexOf(line);
      var pbmLeft = line.pbm?.quantityMilli ?? 0;
      var checkedLeft = line.checkedMilli;
      for (final (position, batch) in chosen.indexed) {
        final quantity = allocations[position].quantityMilli;
        final target = position == 0 ? line : _splitLine(line);
        target
          ..quantityMilli = quantity
          ..controlled = incomplete
              ? ControlledRelease.pending(reason: reason, pharmacist: who, batch: batch)
              : ControlledRelease.complete(form: form.copy(), batch: batch, pharmacist: who, today: today);
        // PBM e conferência do orçamento se dividem na ordem dos lotes.
        if (line.pbm case final pbm?) {
          final take = pbmLeft < quantity ? pbmLeft : quantity;
          pbmLeft -= take;
          target.pbm = take <= 0
              ? null
              : PbmLine(quantityMilli: take, listPriceCents: pbm.listPriceCents, pbmPriceCents: pbm.pbmPriceCents);
        }
        if (checkedLeft != null) {
          final take = checkedLeft < quantity ? checkedLeft : quantity;
          checkedLeft -= take;
          target.checkedMilli = take;
        }
        if (position > 0) cart.lines.insert(index + position, target);
      }
      if (requested < previous) {
        _recordItemChange(ItemChange.reduce, line, previousMilli: previous, quantityMilli: requested, releasedBy: reducedBy);
      }
      _clearPayments();
      reprice();
      _nextControlled();
      // Sem dados pessoais no log: só o produto, os lotes e quem liberou.
      logger?.info(incomplete ? 'Controlado liberado com a receita incompleta' : 'Receita do controlado lançada', fields: {
        'product_code': pending.product.code,
        'batch_number': chosen.map((batch) => batch.number).join(','),
        if (pharmacist != null) 'pharmacist_code': pharmacist.code,
      });
      return true;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Sem saldo em lote (estoque negativo): o farmacêutico libera e os dados do SNGPC ficam pendentes.
  Future<bool> releaseControlledPending({
    required String reason,
    required int quantityMilli,
    required String code,
    required String pin,
    LocalUser? reducedBy,
  }) async {
    final pending = pendingControlled;
    if (pending == null || actor == null || busy) return false;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      if (quantityMilli <= 0) throw const PosException('FA975');
      if (controlledBatches(pending.product).any((batch) => batch.availableMilli >= quantityMilli)) {
        throw const PosException('FA989');
      }
      if (reason.trim().isEmpty) throw const PosException('FA986');
      final previous = pending.line.quantityMilli;
      if (quantityMilli < previous && reducedBy == null && itemNeedsRelease(ItemChange.reduce, pending.line)) {
        throw const PosException('FA757');
      }
      final pharmacist = await _pharmacist(code, pin);
      final release = ControlledRelease.pending(reason: reason, pharmacist: (id: pharmacist.id, name: pharmacist.name));
      pending.line
        ..quantityMilli = quantityMilli
        ..controlled = release;
      if (quantityMilli < previous) {
        _recordItemChange(ItemChange.reduce, pending.line, previousMilli: previous, quantityMilli: quantityMilli, releasedBy: reducedBy);
      }
      _clearPayments();
      reprice();
      _nextControlled();
      logger?.warn('Controlado liberado sem saldo em lote', fields: {
        'product_code': pending.product.code,
        'pharmacist_code': pharmacist.code,
      });
      return true;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Volta aos itens sem preencher: o controlado continua na venda, marcado como sem receita.
  void cancelControlled() {
    pendingControlled = null;
    _payAfterControlled = false;
    _quoteAfterControlled = null;
    notice = null;
    notifyListeners();
  }

  /// "Não vender": tira o controlado da venda e segue para o próximo (ou para o pagamento).
  void dropControlled({LocalUser? releasedBy}) {
    final pending = pendingControlled;
    if (pending == null) return;
    if (releasedBy == null && itemNeedsRelease(ItemChange.remove, pending.line)) return _fail('FA757');
    _recordItemChange(ItemChange.remove, pending.line, previousMilli: pending.line.quantityMilli, quantityMilli: 0, releasedBy: releasedBy);
    cart.lines.remove(pending.line);
    _clearPayments();
    reprice();
    notice = null;
    _nextControlled();
    notifyListeners();
  }

  /// Sangria: até o limite do operador, vale na hora (devolve true); acima, devolve false e a tela
  /// pede quem libere. Nunca retira mais do que o dinheiro que deve estar na gaveta (FA993).
  Future<bool?> withdraw(int amountCents, String reason, {String? returnId}) async {
    final current = operator;
    final open = session;
    if (current == null || open == null || busy) return null;
    try {
      _checkMovement(amountCents, reason);
      if (amountCents > database.cashInDrawerCents(open.id)) throw const PosException('FA993');
      if (withdrawalNeedsRelease(current, amountCents)) {
        notice = null;
        notifyListeners();
        return false;
      }
      await _recordMovement('withdrawal', amountCents, reason, current, null, returnId: returnId);
      return true;
    } on PosException catch (error) {
      _fail(error.code);
      return null;
    }
  }

  /// Quem libera a sangria acima do limite: outra pessoa, com limite que cubra o valor.
  Future<bool> releaseWithdrawal(int amountCents, String reason, String code, String pin, {String? returnId}) async {
    final current = operator;
    final open = session;
    if (current == null || open == null || busy) return false;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      _checkMovement(amountCents, reason);
      if (amountCents > database.cashInDrawerCents(open.id)) throw const PosException('FA993');
      final releaser = await _supervisor(code, pin);
      checkWithdrawalReleaser(operator: current, releaser: releaser, amountCents: amountCents);
      await _recordMovement('withdrawal', amountCents, reason, current, releaser, returnId: returnId);
      return true;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Documento de devolução em dinheiro ainda não pago: deste terminal (sem internet) ou da loja.
  Future<Map<String, dynamic>?> findReturnDocument(String code) async {
    final value = code.trim().toUpperCase();
    final local = database.localCashReturn(value);
    if (local != null) return local;
    final lookup = returnDocument;
    if (lookup == null) {
      _fail('FA896');
      return null;
    }
    try {
      return await lookup(value);
    } on ApiException catch (error) {
      notice = ErrorDisplay.fromCode(error.code, traceId: error.traceId);
      notifyListeners();
      return null;
    }
  }

  /// Crédito de devolução para pagar a compra: o saldo da central menos o que este terminal
  /// usou e ainda não enviou; sem internet, os créditos feitos aqui. Devolve o saldo sem contar esta venda.
  Future<({String id, String code, int balanceCents})?> findReturnCredit(String code) async {
    final value = code.trim().toUpperCase();
    if (value.isEmpty) return null;
    Map<String, dynamic>? found;
    var balanceCents = 0;
    final lookup = returnCredit;
    var offline = lookup == null;
    if (lookup != null) {
      try {
        found = await lookup(value);
        balanceCents = ((found['balance'] as num) * 100).round() - database.unsentReturnCreditCents(found['id'] as String);
      } on ApiException catch (error) {
        if (!const {'FA001', 'FA008', 'FA009'}.contains(error.code)) {
          notice = ErrorDisplay.fromCode(error.code, traceId: error.traceId);
          notifyListeners();
          return null;
        }
        offline = true;
      }
    }
    if (offline) {
      found = database.localReturnCredit(value);
      if (found != null) balanceCents = ((found['balance'] as num) * 100).round();
    }
    if (found == null || balanceCents - cart.creditInCart(found['id'] as String) <= 0) {
      _fail('FA872');
      return null;
    }
    notice = null;
    notifyListeners();
    return (id: found['id'] as String, code: found['code'] as String, balanceCents: balanceCents);
  }

  /// Venda para devolver: da central (com internet; qualquer caixa da loja) ou, sem internet, deste terminal.
  Future<Map<String, dynamic>?> findSaleForReturn(String code) async {
    final value = code.trim();
    if (value.isEmpty) return null;
    final lookup = saleForReturn;
    if (lookup != null) {
      try {
        return await lookup(value);
      } on ApiException catch (error) {
        if (!const {'FA001', 'FA008', 'FA009'}.contains(error.code)) {
          notice = ErrorDisplay.fromCode(error.code, traceId: error.traceId);
          notifyListeners();
          return null;
        }
      }
    }
    final local = database.localSaleForReturn(value, now: _clock());
    if (local == null) _fail('FA891');
    return local;
  }

  /// A devolução desta venda precisa da liberação de outra pessoa? Fora do prazo, sempre; no
  /// prazo, quando o operador não tem a permissão "Fazer devolução".
  bool returnNeedsAuthorization(Map<String, dynamic> sale) =>
      sale['late'] == true || !(operator?.can('sales.return') ?? false);

  /// Grava a devolução (documento, itens e destino), põe na outbox e imprime o comprovante.
  /// [quantities] em milésimos por item da venda. Devolve o documento, ou null com o aviso na tela.
  Future<({String id, String code, int totalCents, String destination})?> makeReturn({
    required Map<String, dynamic> sale,
    required Map<String, int> quantities,
    required String reason,
    required String destination,
    String code = '',
    String pin = '',
  }) async {
    final current = operator;
    final open = session;
    if (current == null || open == null || busy || quoteMode) return null;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      if (!cart.isEmpty || paying) throw const PosException('FA998');
      if (reason.trim().isEmpty || reason.trim().length > 500) throw const PosException('FA870');
      if (destination == 'agreement' && sale['has_agreement'] != true) throw const PosException('FA897');
      if (destination == 'store_credit' && sale['has_store_credit'] != true) throw const PosException('FA846');
      if (!returnDestinationLabels.containsKey(destination)) throw const PosException('FA894');
      const uuid = Uuid();
      final items = <Map<String, Object?>>[];
      final printed = <({String name, int quantityMilli, bool byWeight, int amountCents})>[];
      var totalCents = 0;
      for (final item in ((sale['items'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
        final quantity = quantities[item['id']] ?? 0;
        if (quantity <= 0) continue;
        if (item['controlled'] == true) throw const PosException('FA893');
        final sold = ((item['quantity'] as num) * 1000).round();
        final returned = ((item['returned_quantity'] as num) * 1000).round();
        final lineTotal = ((item['total'] as num) * 100).round();
        final returnedCents = ((item['returned_amount'] as num) * 100).round();
        if (quantity > sold - returned) throw const PosException('FA892');
        final amount = quantity == sold - returned ? lineTotal - returnedCents : (lineTotal * quantity / sold).round();
        totalCents += amount;
        items.add({'id': uuid.v7(), 'sale_item_id': item['id'], 'quantity': quantity / 1000, 'amount': amount / 100});
        printed.add((name: '${item['product_code']} ${item['product_name']}', quantityMilli: quantity, byWeight: soldByWeight(item['product_code']), amountCents: amount));
      }
      if (items.isEmpty || totalCents <= 0) throw const PosException('FA871');
      LocalUser? authorizer;
      if (returnNeedsAuthorization(sale)) {
        if (sale['late'] == true && code.trim().isEmpty && _remoteSupervisor == null) throw const PosException('FA898');
        authorizer = await _supervisor(code, pin);
        if (authorizer.id == current.id || !authorizer.can('sales.return')) throw const PosException('FA895');
      }
      final cashbackRefundCents = returnCashbackRefundCents(sale, totalCents);
      final now = _clock();
      final number = database.nextReturnNumber;
      final documentCode = 'D${terminalNumber() ?? 0}-${number.toString().padLeft(6, '0')}';
      final id = uuid.v7();
      database.saveReturn({
        'id': id,
        'number': number,
        'cash_session_id': open.id,
        'sale_id': sale['id'],
        'operator_id': current.id,
        'authorized_by': authorizer?.id,
        'reason': reason.trim(),
        'destination': destination,
        'returned_at': now.toUtc().toIso8601String(),
        'items': items,
        'total': totalCents / 100,
      }, code: documentCode, saleCode: sale['code'] as String, now: now, cashbackRefundCents: cashbackRefundCents);
      logger?.info('Devolução registrada', fields: {
        'return_code': documentCode,
        'destination': destination,
        'items': items.length,
        if (authorizer != null) 'authorizer_code': authorizer.code,
      });
      info = 'Devolução $documentCode registrada: ${formatCents(totalCents - cashbackRefundCents)}, ${returnDestinationLabels[destination]!.toLowerCase()}'
          '${cashbackRefundCents > 0 ? ', e ${formatCents(cashbackRefundCents)} volta como cashback' : ''}.';
      onSaleSaved?.call();
      final lines = buildReturnReceipt(
        fiscal: database.fiscal,
        code: documentCode,
        saleCode: sale['code'] as String,
        items: printed,
        totalCents: totalCents,
        destination: destination,
        reason: reason.trim(),
        cashbackRefundCents: cashbackRefundCents,
        operatorName: current.name,
        authorizerName: authorizer?.name,
        at: now,
        terminalNumber: terminalNumber() ?? 0,
      );
      busy = false;
      await _printLines(documentCode, lines);
      return (id: id, code: documentCode, totalCents: totalCents - cashbackRefundCents, destination: destination);
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  // ---- PBM ----

  /// Programas de benefício ligados na loja. Sem internet: FA797 (a venda segue pelo preço normal).
  Future<List<Map<String, dynamic>>?> loadPbmPrograms() async {
    final lookup = pbmPrograms;
    if (lookup == null) {
      _fail('FA797');
      return null;
    }
    try {
      return await lookup();
    } on ApiException catch (error) {
      _fail(_offline(error.code) ? 'FA797' : error.code);
      return null;
    }
  }

  static bool _offline(String code) => const {'FA001', 'FA008', 'FA009'}.contains(code);

  /// Consulta o programa com os itens da venda e aplica o preço dele nos itens aceitos. Um PBM por
  /// venda: aplicar de novo desfaz o anterior. O desconto do programa substitui os outros no item.
  Future<bool> applyPbm({required String programId, required String programName, required String beneficiary}) async {
    final authorize = pbmAuthorize;
    if (busy || quoteMode) return false;
    if (authorize == null) {
      _fail('FA797');
      return false;
    }
    if (cart.isEmpty) {
      _fail('FA796');
      return false;
    }
    final document = beneficiary.replaceAll(RegExp(r'[^0-9A-Za-z]'), '').toUpperCase();
    if (document.length < 4 || document.length > 30) {
      _fail('FA005');
      return false;
    }
    _undoPbm('PBM consultado de novo');
    // Um item por produto: o primeiro da venda (o programa responde por produto).
    final byProduct = <String, CartLine>{};
    for (final line in cart.lines) {
      byProduct.putIfAbsent(line.product.id, () => line);
    }
    busy = true;
    notice = null;
    info = null;
    notifyListeners();
    try {
      final result = await authorize(programId, document, [
        for (final line in byProduct.values)
          {'productId': line.product.id, 'quantity': line.quantityMilli / 1000, 'unitPrice': line.unitPriceCents / 100},
      ]);
      int cents(Object? value) => (((value as num?) ?? 0) * 100).round();
      for (final item in ((result['items'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
        final line = byProduct[item['productId']];
        if (line == null) continue;
        line.pbm = PbmLine(
          quantityMilli: (((item['quantity'] as num?) ?? 0) * 1000).round(),
          listPriceCents: cents(item['listPrice']),
          pbmPriceCents: cents(item['pbmPrice']),
        );
        line.setDiscount(0);
        line.release = null;
      }
      cart.pbm = PbmSale(
        authorizationId: '${result['id']}',
        programName: programName,
        beneficiaryMasked: maskPbmDocument(document),
        externalId: result['externalId'] as String?,
      );
      busy = false;
      reprice();
      info = 'PBM $programName aplicado: economia de ${formatCents(cart.pbmBenefitCents)}.';
      logger?.info('PBM aplicado', fields: {'items': cart.lines.where((line) => line.pbm != null).length});
      return true;
    } on ApiException catch (error) {
      notice = ErrorDisplay.fromCode(_offline(error.code) ? 'FA797' : error.code, traceId: error.traceId);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Tira o PBM da venda (desfaz no programa); os itens voltam ao preço normal.
  void removePbm() {
    if (cart.pbm == null) return;
    _undoPbm('PBM retirado pelo operador');
    reprice();
    info = 'PBM retirado: os itens voltaram ao preço normal.';
    notifyListeners();
  }

  /// Desfaz a autorização no programa (sem esperar; sem internet, ela expira na central) e tira o
  /// preço do programa dos itens.
  void _undoPbm(String reason) {
    final current = cart.pbm;
    if (current == null) return;
    cart.pbm = null;
    for (final line in cart.lines) {
      line.pbm = null;
    }
    final undo = pbmUndo;
    if (undo == null || current.confirmedSaleId != null) return;
    unawaited(undo(current.authorizationId, reason).catchError((Object error) {
      logger?.warn('Autorização do PBM não desfeita', fields: {'error': '$error'});
    }));
  }

  /// O PBM vale para os itens como foram autorizados: item do programa retirado, com outra
  /// quantidade ou com outro preço desfaz o PBM da venda.
  void _checkPbm() {
    if (cart.pbm == null) return;
    final changed = cart.lines.every((line) => line.pbm == null) ||
        cart.lines.any((line) =>
            line.pbm != null && (line.pbm!.quantityMilli != line.quantityMilli || line.pbm!.listPriceCents != line.unitPriceCents));
    if (!changed) return;
    _undoPbm('Itens do PBM alterados');
    info = 'O PBM foi desfeito porque os itens do programa mudaram. Aplique de novo, se for o caso.';
  }

  /// Confirma o PBM com a venda antes de gravar. Sem internet ou com recusa, a venda continua aberta.
  Future<bool> _confirmPbm(String saleId) async {
    final current = cart.pbm;
    final confirm = pbmConfirm;
    if (current == null) return true;
    if (current.confirmedSaleId == saleId) return true;
    if (confirm == null) {
      notice = ErrorDisplay.fromCode('FA797');
      return false;
    }
    try {
      await confirm(current.authorizationId, saleId);
      current.confirmedSaleId = saleId;
      return true;
    } on ApiException catch (error) {
      notice = ErrorDisplay.fromCode(_offline(error.code) ? 'FA797' : error.code, traceId: error.traceId);
      return false;
    }
  }

  // ---- Cashback ----

  /// Cashback do cliente da venda, buscado na central (só com internet). Vazio: sem cliente, ainda
  /// não buscado ou sem internet ([cashbackOffline]).
  ({int availableCents, int waitingCents, bool consent, int maxUseBp, int waitingDays, int validityDays})? saleCashback;
  bool cashbackOffline = false;

  Future<void> loadCashback() async {
    final customer = cart.customer;
    final lookup = cashbackBalance;
    saleCashback = null;
    cashbackOffline = false;
    if (customer == null || lookup == null) return notifyListeners();
    try {
      final data = await lookup(customer.id);
      final policy = (data['policy'] as Map?)?.cast<String, dynamic>() ?? const {};
      saleCashback = (
        availableCents: (((data['available'] as num?) ?? 0) * 100).round(),
        waitingCents: (((data['waiting'] as num?) ?? 0) * 100).round(),
        consent: data['consent'] == true,
        maxUseBp: (((policy['max_use_percent'] as num?) ?? 50) * 100).round(),
        waitingDays: (policy['waiting_days'] as num?)?.toInt() ?? 0,
        validityDays: (policy['validity_days'] as num?)?.toInt() ?? 90,
      );
    } on ApiException catch (error) {
      cashbackOffline = const {'FA001', 'FA008', 'FA009'}.contains(error.code);
    }
    notifyListeners();
  }

  int get cashbackInCartCents =>
      cart.payments.where((p) => p.method == PaymentMethod.cashback).fold(0, (sum, p) => sum + p.amountCents);

  /// Quanto ainda dá para pagar com cashback nesta venda: o saldo e o máximo da rede.
  int get cashbackUsableCents {
    final info = saleCashback;
    if (info == null || !info.consent) return 0;
    final max = (cart.totalCents * info.maxUseBp * 2 + 10000) ~/ 20000 - cashbackInCartCents;
    final balance = info.availableCents;
    final usable = max < balance ? max : balance;
    return usable > 0 ? usable : 0;
  }

  /// Ganho estimado nesta venda (a central confirma): percentual de cada item sobre o que foi pago
  /// sem cashback, arredondado no centavo como na central.
  int get cashbackEarnEstimateCents {
    final info = saleCashback;
    final total = cart.totalCents;
    if (info == null || !info.consent || total <= 0) return 0;
    var weighted = 0;
    for (final line in cart.lines) {
      weighted += line.totalCents * (line.product.cashbackBp ?? 0);
    }
    final paid = total - cashbackInCartCents;
    if (weighted <= 0 || paid <= 0) return 0;
    final numerator = weighted * paid;
    final denominator = 10000 * total;
    return (2 * numerator + denominator) ~/ (2 * denominator);
  }

  /// Reserva o cashback na central e lança o pagamento. Sem internet, não dá (FA855).
  Future<bool> addCashback(int amountCents, {String? formId, String? formName}) async {
    final customer = cart.customer;
    final reserve = cashbackReserve;
    if (busy) return false;
    try {
      if (customer == null) throw const PosException('FA983');
      if (reserve == null || cashbackOffline) throw const PosException('FA855');
      final info = saleCashback;
      if (info != null && !info.consent) throw const PosException('FA849');
      if (amountCents <= 0) throw const PosException('FA972');
      if (info != null && amountCents > cashbackUsableCents) {
        throw PosException(amountCents > info.availableCents ? 'FA850' : 'FA851');
      }
    } on PosException catch (error) {
      _fail(error.code);
      return false;
    }
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final result = await reserve(customer.id, amountCents / 100, cart.totalCents / 100);
      busy = false;
      addPayment(Payment(
        method: PaymentMethod.cashback,
        amountCents: amountCents,
        reservationId: '${result['reservation_id']}',
        formId: formId,
        formName: formName,
      ));
      final info = saleCashback;
      if (info != null) {
        saleCashback = (
          availableCents: (((result['balance'] as num?) ?? 0) * 100).round(),
          waitingCents: info.waitingCents,
          consent: info.consent,
          maxUseBp: info.maxUseBp,
          waitingDays: info.waitingDays,
          validityDays: info.validityDays,
        );
      }
      return true;
    } on ApiException catch (error) {
      final offline = const {'FA001', 'FA008', 'FA009'}.contains(error.code);
      if (offline) cashbackOffline = true;
      notice = ErrorDisplay.fromCode(offline ? 'FA855' : error.code, traceId: error.traceId);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Libera reservas de cashback (venda desistida). Sem internet, a central libera sozinha em 2 horas.
  void _releaseCashback(Iterable<Payment> payments) {
    final release = cashbackRelease;
    if (release == null) return;
    for (final payment in payments.toList()) {
      final id = payment.reservationId;
      if (id == null) continue;
      unawaited(release(id).catchError((Object error) {
        logger?.warn('Reserva de cashback não liberada', fields: {'error': '$error'});
      }));
      if (saleCashback case final info?) {
        saleCashback = (
          availableCents: info.availableCents + payment.amountCents,
          waitingCents: info.waitingCents,
          consent: info.consent,
          maxUseBp: info.maxUseBp,
          waitingDays: info.waitingDays,
          validityDays: info.validityDays,
        );
      }
    }
  }

  void _clearPayments() {
    _releaseCashback(cart.payments.where((payment) => payment.method == PaymentMethod.cashback));
    cart.payments.clear();
  }

  /// Parte do cashback numa devolução: a proporção acumulada do que já voltou da venda, para a soma
  /// das devoluções fechar no centavo com o que foi usado (a mesma conta da central).
  int returnCashbackRefundCents(Map<String, dynamic> sale, int returnCents) {
    int cents(Object? value) => (((value as num?) ?? 0) * 100).round();
    final used = cents(sale['cashback_used']);
    final total = cents(sale['total']);
    if (used <= 0 || total <= 0) return 0;
    final numerator = used * (cents(sale['returned_total']) + returnCents);
    final cumulative = (2 * numerator + total) ~/ (2 * total);
    final refund = cumulative - cents(sale['cashback_refunded']);
    return refund < 0 ? 0 : (refund > returnCents ? returnCents : refund);
  }

  // ---- Crediário ----

  /// Hoje em São Paulo, como a central conta os vencimentos.
  String get creditToday => saoPauloDay(_clock());

  /// Crediário de um cliente com o que este terminal ainda não enviou.
  CreditAccount? creditAccountOf(String customerId, CreditAccount? base) =>
      base?.withPending(database.pendingCreditEvents(customerId));

  /// Crediário do cliente da venda, hoje (sem o que já está lançado nesta venda).
  CreditSummary? get saleCredit {
    final customer = cart.customer;
    return customer == null ? null : creditAccountOf(customer.id, customer.credit)?.summary(creditToday);
  }

  /// Quanto desta venda já está lançado no crediário.
  int get creditInCartCents =>
      cart.payments.where((p) => p.method == PaymentMethod.storeCredit).fold(0, (sum, p) => sum + p.amountCents);

  /// Parcelas de um valor no crediário do cliente da venda, como a central vai calcular.
  List<ScheduledInstallment> creditPlan(int amountCents, int count) {
    final account = cart.customer?.credit;
    if (account == null || amountCents <= 0 || count < 1) return const [];
    return creditSchedule(account.terms, creditToday, amountCents, count);
  }

  /// O valor no crediário (com o que já está na venda) passa do limite do operador?
  bool creditNeedsRelease(int amountCents) {
    final current = operator;
    if (current == null) return false;
    final limit = creditSaleLimitCents(current);
    return limit != null && creditInCartCents + amountCents > limit;
  }

  void _checkCreditPayment(int amountCents, int count) {
    final customer = cart.customer;
    final account = customer == null ? null : creditAccountOf(customer.id, customer.credit);
    if (account == null) throw const PosException('FA834');
    if (account.blocked) throw const PosException('FA840');
    final summary = account.summary(creditToday);
    if (summary.blockedByOverdue) throw const PosException('FA841');
    if (count < 1 || count > account.policy.maxInstallments) throw const PosException('FA843');
    if (creditInCartCents + amountCents > summary.availableCents) throw const PosException('FA842');
  }

  /// Confere o crediário antes de pedir a liberação: o erro aparece na tela e devolve falso.
  bool checkCreditPayment(int amountCents, int count) {
    try {
      _checkCreditPayment(amountCents, count);
      return true;
    } on PosException catch (error) {
      _fail(error.code);
      return false;
    }
  }

  /// Quem libera a venda no crediário acima do limite do operador: outra pessoa, com limite que cubra.
  Future<({String supervisorId, String supervisorName, String reason})?> releaseCredit(
    int amountCents,
    String code,
    String pin,
    String reason,
  ) async {
    final current = operator;
    if (current == null || busy) return null;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final releaser = await _supervisor(code, pin);
      if (releaser.id == current.id) throw const PosException('FA845');
      final limit = creditSaleLimitCents(releaser);
      if (limit != null && creditInCartCents + amountCents > limit) throw const PosException('FA845');
      logger?.info('Crediário liberado acima do limite', fields: {'releaser_code': releaser.code});
      return (supervisorId: releaser.id, supervisorName: releaser.name, reason: reason.trim());
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Clientes com crediário guardados no terminal, para o recebimento.
  List<({String id, String name, int code})> creditCustomers(String query) => database.localCreditCustomers(query);

  /// Crediário do cliente para o recebimento: o que a central mandou mais o que ainda não subiu.
  ({String name, int code, CreditAccount account})? creditForReceipt(String customerId) {
    final row = database.customerById(customerId);
    final base = row == null ? null : CreditAccount.fromJson(row['credit']);
    final account = creditAccountOf(customerId, base);
    if (row == null || account == null) return null;
    return (name: row['name']! as String, code: row['code']! as int, account: account);
  }

  /// Clientes do recebimento já montados, pela marca do que muda o crediário (LocalDatabase.creditRevision).
  final _creditInfoCache = <String, ({String revision, CreditCustomerInfo? info})>{};

  /// Cliente do crediário para a tela de recebimento (cadastro, crediário com o que não subiu e números).
  /// A tela pede a cada redesenho (e a lista, para cada cliente a cada tecla): enquanto nada mudou
  /// no cliente nem na fila, devolve o mesmo, sem ler o cadastro e a fila de novo.
  CreditCustomerInfo? creditCustomerInfo(String customerId) {
    final revision = database.creditRevision(customerId);
    final cached = _creditInfoCache[customerId];
    if (cached != null && cached.revision == revision) return cached.info;
    final row = database.customerById(customerId);
    final account = row == null ? null : creditAccountOf(customerId, CreditAccount.fromJson(row['credit']));
    final info = row == null || account == null ? null : CreditCustomerInfo.fromRow(row, account);
    if (_creditInfoCache.length > 200) _creditInfoCache.clear();
    _creditInfoCache[customerId] = (revision: revision, info: info);
    return info;
  }

  /// Clientes com crediário no terminal para a lista do recebimento, com os dados do cadastro.
  List<CreditCustomerInfo> creditReceiptCustomers(String query) => [
    for (final customer in creditCustomers(query))
      ?creditCustomerInfo(customer.id),
  ];

  /// Permissão de cada ação do crediário no caixa.
  static const creditActionPermissions = {
    'due_date': 'credit.change_due',
    'renegotiate': 'credit.renegotiate',
    'debit': 'credit.debit',
  };

  /// O caixa faz as ações do crediário (precisa da central)?
  bool get canEditCredit => customers != null && screen == 'cashier';

  /// Altera o vencimento ([kind] 'due_date'), reparcela ('renegotiate') ou lança débito ('debit') no
  /// crediário do cliente, com internet. Quem está no terminal precisa da permissão, ou alguém que a
  /// tem libera ([authorizedBy]). Devolve null quando gravou ou o código do erro (sem internet,
  /// FA984), que também fica no aviso.
  Future<String?> creditAction({
    required String customerId,
    required String kind,
    required Map<String, Object?> data,
    String? authorizedBy,
  }) async {
    final service = customers;
    final permission = creditActionPermissions[kind];
    final responsible = authorizedBy ?? actor?.id;
    if (service == null || permission == null || responsible == null || busy) return 'FA000';
    if (authorizedBy == null && !can(permission)) {
      _fail('FA002');
      return 'FA002';
    }
    busy = true;
    notice = null;
    notifyListeners();
    try {
      await service.creditAction(customerId: customerId, operatorId: responsible, kind: kind, data: data);
      return null;
    } on ApiException catch (error) {
      final code = const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code;
      notice = ErrorDisplay.fromCode(code, traceId: error.traceId);
      return code;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Cliente do atendimento, se tiver crediário: a tela de recebimento já abre nele.
  String? get creditReceiptCustomerId {
    final customer = cart.customer;
    return customer == null || creditCustomerInfo(customer.id) == null ? null : customer.id;
  }

  /// Recebe tudo o que está em aberto (ou parte, amortizando) numa forma só.
  Future<bool> receiveCredit({
    required String customerId,
    required int amountCents,
    required String method,
    String? cardBrand,
    String? authorizationCode,
  }) => receiveCreditPayments(
    customerId: customerId,
    payments: [(method: method, amountCents: amountCents, cardBrand: cardBrand, authorizationCode: authorizationCode)],
  );

  /// Quanto as parcelas inteiras valem hoje (multa e juros incluídos). Sem lista, tudo em aberto.
  int creditSelectedCents(CreditAccount account, Set<String>? installmentIds) {
    final today = creditToday;
    return account.installments
        .where((state) => installmentIds == null || installmentIds.contains(state.id))
        .fold(0, (sum, state) => sum + creditPosition(state, today, account.policy).totalCents);
  }

  /// A conta do recebimento hoje, igual à da central. [picks] nulo: tudo o que pode ser recebido (a
  /// parcela de venda ainda não enviada fica de fora).
  CreditReceiptPlan creditPlanOf(
    CreditAccount account, {
    List<CreditReceiptPick>? picks,
    int paidCents = 0,
    CreditAbatement abatement = const CreditAbatement(),
  }) => creditReceiptPlan(
    account.installments,
    picks ?? [for (final state in account.installments) if (!state.pending) (installmentId: state.id, line: null)],
    paidCents,
    creditToday,
    account.policy,
    account.terms,
    waiveFee: abatement.waiveFee,
    waiveInterest: abatement.waiveInterest,
    discountCents: abatement.discountCents,
    roundingCents: abatement.roundingCents,
  );

  /// Troco de um recebimento: o que passa do valor devido, só se houver dinheiro que cubra.
  /// Nulo quando passa e o dinheiro não cobre (cartão ou PIX acima do devido).
  int? creditChangeCents(int dueCents, List<CreditReceiptPayment> payments) {
    final paid = payments.fold(0, (sum, payment) => sum + payment.amountCents);
    if (paid <= dueCents) return 0;
    final cash = payments.where((payment) => payment.method == 'cash').fold(0, (sum, payment) => sum + payment.amountCents);
    return paid - dueCents <= cash ? paid - dueCents : null;
  }

  /// Quanto foi abatido: em reais e, no desconto, em centésimos de ponto do total sem o que foi
  /// retirado (a mesma conta da central).
  ({int cents, int percentHundredths}) creditAbatementValue(CreditAbatementKind kind, CreditReceiptPlan plan) {
    final waived = plan.waivedFeeCents + plan.waivedInterestCents;
    switch (kind) {
      case CreditAbatementKind.waiver:
        return (cents: waived, percentHundredths: 0);
      case CreditAbatementKind.rounding:
        return (cents: plan.roundingCents, percentHundredths: 0);
      case CreditAbatementKind.discount:
        final base = plan.totalCents - waived;
        final percent = base == 0 ? 0 : (2 * plan.discountCents * 10000 + base) ~/ (2 * base);
        return (cents: plan.discountCents, percentHundredths: percent);
    }
  }

  /// Limites do desconto que a pessoa passaria (os códigos dos tipos de limite); no arredondamento, o dele.
  List<String> _creditLimitsExceeded(LocalUser user, CreditAbatementKind kind, CreditReceiptPlan plan) {
    final value = creditAbatementValue(kind, plan);
    bool above(int amount, int? limit) => limit != null && amount > limit;
    return switch (kind) {
      CreditAbatementKind.waiver => const [],
      CreditAbatementKind.discount => [
        if (above(value.percentHundredths, creditDiscountPercentLimit(user))) 'credit_discount_percent',
        if (above(value.cents, creditDiscountLimitCents(user))) 'credit_discount_amount',
      ],
      CreditAbatementKind.rounding => [if (above(value.cents, creditRoundingLimitCents(user))) 'credit_rounding'],
    };
  }

  bool _creditCovers(LocalUser user, CreditAbatementKind kind, CreditReceiptPlan plan) => kind == CreditAbatementKind.waiver
      ? user.can('credit.waive_charges')
      : _creditLimitsExceeded(user, kind, plan).isEmpty;

  /// Abatimentos que passam do que o operador pode e ainda não têm liberação que valha para este valor:
  /// se o valor subiu depois da liberação, precisa de outra.
  List<CreditAbatementKind> creditAbatementNeeds(
    CreditReceiptPlan plan, [
    Map<CreditAbatementKind, CreditAbatementRelease> releases = const {},
  ]) {
    final current = operator;
    if (current == null) return const [];
    return [
      for (final kind in CreditAbatementKind.values)
        if (creditAbatementValue(kind, plan).cents > 0 &&
            !_creditCovers(current, kind, plan) &&
            !_creditReleased(current, kind, plan, releases[kind]))
          kind,
    ];
  }

  bool _creditReleased(LocalUser current, CreditAbatementKind kind, CreditReceiptPlan plan, CreditAbatementRelease? release) {
    if (release == null || release.supervisorId == current.id) return false;
    final value = creditAbatementValue(kind, plan);
    if (value.cents > release.cents || value.percentHundredths > release.percentHundredths) return false;
    final releaser = database.userById(release.supervisorId);
    return releaser != null && _creditCovers(releaser, kind, plan);
  }

  /// Pedido de liberação à distância dos abatimentos: leva um dos limites (ou a permissão); os outros são
  /// conferidos aqui, com o perfil de quem liberou.
  ({String permission, String description, String? limitType, double? value}) creditAbatementAsk(
    List<CreditAbatementKind> kinds,
    CreditReceiptPlan plan,
  ) {
    final current = operator;
    String? limitType;
    double? value;
    for (final kind in kinds) {
      if (current == null || limitType != null) break;
      limitType = _creditLimitsExceeded(current, kind, plan).firstOrNull;
      if (limitType == null) continue;
      final asked = creditAbatementValue(kind, plan);
      value = (limitType == 'credit_discount_percent' ? asked.percentHundredths : asked.cents) / 100;
    }
    return (
      permission: kinds.contains(CreditAbatementKind.waiver) ? 'credit.waive_charges' : 'sales.sell',
      description: 'Crediário: ${creditAbatementSummary(kinds, plan)}',
      limitType: limitType,
      value: value,
    );
  }

  /// "Desconto de R$ 20,00 (9,76%), Arredondamento de R$ 0,37".
  String creditAbatementSummary(List<CreditAbatementKind> kinds, CreditReceiptPlan plan) => [
    for (final kind in kinds)
      () {
        final value = creditAbatementValue(kind, plan);
        final amount = formatCents(value.cents);
        return switch (kind) {
          CreditAbatementKind.waiver => 'Retirar $amount de multa e juros',
          CreditAbatementKind.discount =>
            'Desconto de $amount (${formatCents(value.percentHundredths).replaceFirst(r'R$ ', '')}%)',
          CreditAbatementKind.rounding => 'Arredondamento de $amount',
        };
      }(),
  ].join(', ');

  /// Supervisor libera os abatimentos do recebimento com código e PIN: outra pessoa, com limite ou
  /// permissão para todos. Vale até o valor liberado. Nulo com o aviso quando não pode.
  Future<Map<CreditAbatementKind, CreditAbatementRelease>?> releaseCreditAbatements(
    List<CreditAbatementKind> kinds,
    CreditReceiptPlan plan,
    String code,
    String pin,
  ) async {
    final current = operator;
    if (current == null || busy) return null;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final supervisor = await _supervisor(code, pin);
      if (supervisor.id == current.id) throw const PosException('FA982');
      for (final kind in kinds) {
        if (!_creditCovers(supervisor, kind, plan)) throw PosException(kind == CreditAbatementKind.waiver ? 'FA757' : 'FA979');
      }
      logger?.info('Abatimento do crediário liberado', fields: {
        'releaser_code': supervisor.code,
        'kinds': [for (final kind in kinds) kind.name].join(','),
      });
      return {
        for (final kind in kinds)
          kind: (
            supervisorId: supervisor.id,
            supervisorName: supervisor.name,
            cents: creditAbatementValue(kind, plan).cents,
            percentHundredths: creditAbatementValue(kind, plan).percentHundredths,
          ),
      };
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Formas de pagamento que a central aceita em um recebimento do crediário.
  static const maxCreditPayments = 20;

  /// Recebe o crediário: os produtos marcados ([picks]; nulo: tudo), com os abatimentos e uma ou mais
  /// formas. Pagando menos, amortiza com o mesmo percentual em tudo. O que passa, no dinheiro, vira
  /// troco. Grava um item só na outbox (a central refaz a conta) e imprime o comprovante.
  /// [expectedDueCents]: o total que a tela mostrou; se a conta mudou nesse meio tempo, não recebe. O
  /// caixa precisa estar sem venda em andamento.
  Future<bool> receiveCreditPayments({
    required String customerId,
    required List<CreditReceiptPayment> payments,
    List<CreditReceiptPick>? picks,
    CreditAbatement abatement = const CreditAbatement(),
    Map<CreditAbatementKind, CreditAbatementRelease> releases = const {},
    int? expectedDueCents,
  }) async {
    final current = operator;
    final open = session;
    if (current == null || open == null || busy || quoteMode) return false;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      if (!cart.isEmpty || paying) throw const PosException('FA998');
      if (payments.isEmpty || payments.length > maxCreditPayments || payments.any((p) => !countedMethods.containsKey(p.method) || p.amountCents <= 0)) {
        throw const PosException('FA972');
      }
      final found = creditForReceipt(customerId);
      if (found == null) throw const PosException('FA834');
      final account = found.account;
      final today = creditToday;
      final selectable = {for (final state in account.installments) if (!state.pending) state.id};
      final chosen = picks ?? [for (final id in selectable) (installmentId: id, line: null as int?)];
      final pending = {for (final state in account.installments) if (state.pending) state.id};
      if (chosen.isEmpty || chosen.any((pick) => pending.contains(pick.installmentId))) throw const PosException('FA296');
      if (!chosen.every((pick) => selectable.contains(pick.installmentId))) throw const PosException('FA348');
      final asked = creditPlanOf(account, picks: chosen, abatement: abatement);
      if (asked.totalCents == 0 || (expectedDueCents != null && asked.dueCents != expectedDueCents)) throw const PosException('FA348');
      // Sempre entra algum dinheiro: o abatimento não pode zerar o recebimento.
      if (asked.dueCents == 0) throw const PosException('FA980');
      if (creditAbatementNeeds(asked, releases).isNotEmpty) throw const PosException('FA978');
      final change = creditChangeCents(asked.dueCents, payments);
      if (change == null) throw const PosException('FA844');
      // O troco sai do dinheiro (do último lançado para o primeiro).
      var changeLeft = change;
      final net = [
        for (final payment in payments.reversed)
          () {
            if (payment.method != 'cash' || changeLeft == 0) return payment;
            final cut = payment.amountCents < changeLeft ? payment.amountCents : changeLeft;
            changeLeft -= cut;
            return (
              method: payment.method,
              amountCents: payment.amountCents - cut,
              cardBrand: payment.cardBrand,
              authorizationCode: payment.authorizationCode,
            );
          }(),
      ].reversed.where((payment) => payment.amountCents > 0).toList();
      final receivedCents = net.fold(0, (sum, payment) => sum + payment.amountCents);
      if (receivedCents <= 0) throw const PosException('FA972');
      final now = _clock();
      final plan = creditPlanOf(account, picks: chosen, paidCents: receivedCents, abatement: abatement);
      final states = creditApplyReceipt(account.installments, plan);
      // A central aceita até 30 letras; passar disso recusaria o recebimento inteiro.
      String? clean(String? text) {
        final value = text?.trim() ?? '';
        return value.isEmpty ? null : String.fromCharCodes(value.runes.take(30));
      }
      final used = {
        for (final kind in creditAbatementNeeds(asked)) kind: releases[kind]!,
      };
      database.saveCreditReceipt({
        'id': const Uuid().v7(),
        'cash_session_id': open.id,
        'customer_id': customerId,
        'received_by': current.id,
        'received_at': now.toUtc().toIso8601String(),
        'lines': [
          for (final pick in chosen) {'installment_id': pick.installmentId, 'line': ?pick.line},
        ],
        'waive_fee': plan.waivedFeeCents > 0,
        'waive_interest': plan.waivedInterestCents > 0,
        'discount': plan.discountCents / 100,
        'rounding': plan.roundingCents / 100,
        'expected_total': plan.dueCents / 100,
        if (used.isNotEmpty)
          'releases': {
            for (final entry in used.entries) entry.key.name: {'supervisor_id': entry.value.supervisorId},
          },
        'payments': [
          for (final payment in net)
            {
              'id': const Uuid().v7(),
              'method': payment.method,
              'amount': payment.amountCents / 100,
              'card_brand': payment.method == 'credit_card' || payment.method == 'debit_card' ? clean(payment.cardBrand) : null,
              'authorization_code': payment.method == 'cash' ? null : clean(payment.authorizationCode),
            },
        ],
      }, now: now);
      final remaining = states.fold(0, (sum, state) => sum + creditPosition(state, today, account.policy).totalCents);
      logger?.info('Recebimento do crediário', fields: {
        'customer_code': found.code,
        'methods': [for (final payment in net) payment.method].join(','),
        'installments': plan.installments.length,
      });
      info = 'Recebimento de ${formatCents(receivedCents)} do crediário de ${found.name} registrado.'
          '${change > 0 ? ' Troco: ${formatCents(change)}.' : ''}';
      onSaleSaved?.call();
      final lines = buildCreditPaymentReceipt(
        fiscal: database.fiscal,
        customerName: found.name,
        customerCode: found.code,
        plan: plan,
        payments: [for (final payment in net) (label: countedMethods[payment.method]!, amountCents: payment.amountCents)],
        changeCents: change,
        remainingCents: remaining,
        nextDue: [for (final state in ([...states]..sort((a, b) => a.dueDate.compareTo(b.dueDate))).take(3)) (dueDate: state.dueDate, openCents: state.principalOpenCents)],
        releasedBy: {for (final release in used.values) release.supervisorName}.toList(),
        operatorName: current.name,
        at: now,
        terminalNumber: terminalNumber() ?? 0,
      );
      busy = false;
      await _printLines('crediario', lines);
      return true;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Suprimento: troco que entra na gaveta. Não precisa de liberação.
  Future<bool> supply(int amountCents, String reason) async {
    final current = operator;
    if (current == null || session == null || busy) return false;
    try {
      _checkMovement(amountCents, reason);
      await _recordMovement('supply', amountCents, reason, current, null);
      return true;
    } on PosException catch (error) {
      _fail(error.code);
      return false;
    }
  }

  void _checkMovement(int amountCents, String reason) {
    if (!cart.isEmpty || paying) throw const PosException('FA998');
    if (amountCents <= 0 || reason.trim().isEmpty || reason.trim().length > 500) throw const PosException('FA994');
  }

  Future<void> _recordMovement(String kind, int amountCents, String reason, LocalUser current, LocalUser? releaser, {String? returnId}) async {
    final now = _clock();
    database.recordCashMovement(
      sessionId: session!.id,
      kind: kind,
      amountCents: amountCents,
      reason: reason.trim(),
      operatorId: current.id,
      releasedBy: releaser?.id,
      returnId: returnId,
      now: now,
    );
    final withdrawal = kind == 'withdrawal';
    logger?.info(withdrawal ? 'Sangria registrada' : 'Suprimento registrado', fields: {
      'user_code': current.code,
      if (releaser != null) 'releaser_code': releaser.code,
    });
    notice = null;
    info = withdrawal ? 'Sangria de ${formatCents(amountCents)} registrada.' : 'Suprimento de ${formatCents(amountCents)} registrado.';
    onSaleSaved?.call();
    final lines = buildCashMovementReceipt(
      fiscal: database.fiscal,
      withdrawal: withdrawal,
      amountCents: amountCents,
      reason: reason.trim(),
      operatorName: current.name,
      releaserName: releaser?.name,
      at: now,
      terminalNumber: terminalNumber() ?? 0,
    );
    await _printLines(withdrawal ? 'sangria' : 'suprimento', lines);
    notifyListeners();
  }

  /// Fechamento com conferência cega: o operador informa o que contou de cada forma, sem ver o
  /// esperado. A diferença é calculada na central. Depois do fechamento, volta para a entrada.
  /// [cashBreakdown] é a contagem por cédulas e moedas, que só vai quando soma o dinheiro informado.
  Future<bool> closeShift(Map<String, int?> countedCents, {String? note, Map<int, int>? cashBreakdown}) async {
    final current = operator;
    final open = session;
    if (current == null || open == null || busy) return false;
    final closing = closingMethods(database.paymentForms);
    try {
      if (!cart.isEmpty || paying) throw const PosException('FA998');
      if (closing.any((item) => countedCents[item.method] == null || countedCents[item.method]! < 0)) {
        throw const PosException('FA997');
      }
      if (note != null && note.trim().length > 500) throw const PosException('FA997');
    } on PosException catch (error) {
      _fail(error.code);
      return false;
    }
    busy = true;
    notifyListeners();
    final now = _clock();
    final counted = {for (final item in closing) item.method: countedCents[item.method]!};
    final breakdown = {...?cashBreakdown}..removeWhere((_, quantity) => quantity <= 0);
    final text = note?.trim();
    database.closeSession(
      sessionId: open.id,
      closedBy: current.id,
      countedCents: counted,
      cashBreakdown: breakdown.isNotEmpty && breakdownTotal(breakdown) == counted['cash'] ? breakdown : null,
      note: text == null || text.isEmpty ? null : text,
      now: now,
    );
    logger?.info('Caixa fechado', fields: {'user_code': current.code});
    onSaleSaved?.call();
    final lines = buildClosingReceipt(
      fiscal: database.fiscal,
      countedCents: counted,
      labels: countedMethods,
      operatorName: current.name,
      openedAt: open.openedAt,
      at: now,
      terminalNumber: terminalNumber() ?? 0,
      note: text,
    );
    busy = false;
    await _printLines('fechamento', lines);
    final printProblem = notice;
    logout();
    session = null;
    notice = printProblem;
    info = 'Caixa fechado. A conferência fica com a gerência.';
    notifyListeners();
    // Momento seguro para aplicar uma atualização já baixada.
    await onShiftClosed?.call();
    return true;
  }

  /// Comprovantes parados na fila da impressora agora (vazio: nenhum).
  final stuckPrints = <StuckPrint>[];

  /// Aviso da faixa do topo enquanto houver comprovante parado. Separado do [notice]: não some com a
  /// próxima venda.
  ErrorDisplay? printAlert;
  final _printWatches = <QueueWatch>{};
  bool retryingPrints = false;

  /// Todo comprovante sai por aqui: manda à impressora e, se ela tem fila, acompanha à parte. Volta
  /// assim que a fila aceita, para o caixa nunca esperar a impressora.
  Future<void> _sendToPrinter(String name, List<ReceiptLine> lines, {SalePrintRef? sale}) async {
    // O mesmo comprovante parado (Reimprimir do painel ou da consulta): sai da fila antes, para não
    // saírem dois. O nome não serve para comparar: duas sangrias seguidas têm o mesmo.
    for (final piece in [...stuckPrints]) {
      final same = sale == null ? identical(piece.lines, lines) : piece.sale?.saleId == sale.saleId && piece.sale?.piece == sale.piece;
      if (!same) continue;
      if (!await _takeFromQueue(piece)) {
        _refreshPrintAlert(code: 'FA416');
        throw const StuckPrintKept();
      }
      _refreshPrintAlert();
    }
    final target = printer();
    final description = target.description;
    final QueueJob? job;
    try {
      if (target is! QueuedReceiptPrinter) {
        await target.print(name, lines);
        if (target is PdfReceiptPrinter) _recordPrint(sale, 'pdf', printer: 'PDF');
        return;
      }
      job = await target.printQueued(name, lines);
    } on SharedPrintFallback {
      _recordPrint(sale, 'pdf_fallback', printer: description);
      rethrow;
    } catch (_) {
      _recordPrint(sale, 'failed', printer: description);
      rethrow;
    }
    if (job == null) return _recordPrint(sale, 'sent', printer: description);
    final piece = StuckPrint(name: name, lines: lines, job: job, printer: description, sale: sale);
    late final QueueWatch watch;
    watch = QueueWatch(job, onChange: (outcome, reason) {
      if (outcome == QueueOutcome.stuck) {
        piece.reason = reason;
        if (!stuckPrints.contains(piece)) {
          stuckPrints.add(piece);
          _recordPrint(sale, 'stuck', printer: description, reason: reason);
          logger?.warn('Comprovante parado na fila da impressora', fields: {'error_code': 'FA415', 'name': name, 'reason': ?reason?.name});
        }
      } else {
        _printWatches.remove(watch);
        stuckPrints.remove(piece);
        _recordPrint(sale, outcome.name, printer: description);
        if (outcome == QueueOutcome.unconfirmed) logger?.info('Impressão sem confirmação da fila', fields: {'name': name});
      }
      _refreshPrintAlert();
    });
    piece._watch = watch;
    _printWatches.add(watch);
  }

  /// Registra na venda o que aconteceu com o comprovante; sobe com a sincronização. Problema aqui nunca
  /// atrapalha o caixa.
  void _recordPrint(SalePrintRef? sale, String outcome, {required String printer, QueueReason? reason}) {
    if (sale == null) return;
    try {
      final now = _clock();
      database.enqueue('sale_print', {
        'id': const Uuid().v7(),
        'sale_id': sale.saleId,
        'user_id': actor?.id,
        'piece': sale.piece,
        'reprint': sale.reprint,
        'outcome': outcome,
        'reason': reason?.name,
        'printer': printer.length > 200 ? printer.substring(0, 200) : printer,
        'printed_at': now.toUtc().toIso8601String(),
      }, now: now);
    } catch (error, stack) {
      logger?.error('Falha ao registrar a impressão', errorCode: 'FA973', error: error, stackTrace: stack);
    }
  }

  void _refreshPrintAlert({String code = 'FA415'}) {
    if (stuckPrints.isEmpty) {
      printAlert = null;
    } else {
      final reason = stuckPrints.map((piece) => piece.reason).nonNulls.firstOrNull;
      final detail = [
        if (stuckPrints.length > 1) 'São ${stuckPrints.length} comprovantes.',
        if (reason != null) 'Motivo: ${reason.label}.',
      ].join(' ');
      final display = ErrorDisplay.fromCode(code);
      printAlert = detail.isEmpty ? display : display.withDetail(detail);
    }
    notifyListeners();
  }

  /// Tira o comprovante parado da fila e para de acompanhar. False: continua na fila (ou acabou de sair).
  Future<bool> _takeFromQueue(StuckPrint piece) async {
    if (!await piece.job.cancel() && (await piece.job.read()).state != QueueState.removed) return false;
    _forgetStuck(piece);
    return true;
  }

  String _printErrorCode(Object error) => error is StuckPrintKept ? 'FA416' : 'FA973';

  void _forgetStuck(StuckPrint piece) {
    piece._watch?.close();
    _printWatches.remove(piece._watch);
    stuckPrints.remove(piece);
  }

  /// "Já saiu": o operador está com o papel na mão.
  void dismissStuckPrints() {
    if (retryingPrints) return;
    logger?.info('Comprovante parado dado como impresso', fields: {'count': stuckPrints.length});
    for (final piece in [...stuckPrints]) {
      _forgetStuck(piece);
      _recordPrint(piece.sale, 'confirmed', printer: piece.printer);
    }
    _refreshPrintAlert();
  }

  /// "Reimprimir" da faixa: tira cada comprovante parado da fila e só então manda de novo, para não
  /// saírem dois quando a impressora voltar. O que não pôde ser tirado fica na fila e não é repetido.
  Future<void> retryStuckPrints() async {
    if (retryingPrints || stuckPrints.isEmpty) return;
    retryingPrints = true;
    notifyListeners();
    try {
      for (final piece in [...stuckPrints]) {
        if (!await _takeFromQueue(piece)) continue;
        final sale = piece.sale;
        await _printLines(piece.name, piece.lines, sale: sale == null ? null : SalePrintRef(sale.saleId, sale.piece, reprint: true));
      }
    } finally {
      retryingPrints = false;
      _refreshPrintAlert(code: 'FA416');
    }
  }

  @override
  void dispose() {
    for (final watch in _printWatches) {
      watch.close();
    }
    super.dispose();
  }

  Future<void> _printLines(String name, List<ReceiptLine> lines, {SalePrintRef? sale}) async {
    try {
      await _sendToPrinter(name, lines, sale: sale);
    } catch (error, stack) {
      logger?.error('Falha ao imprimir o comprovante de caixa', errorCode: _printErrorCode(error), error: error, stackTrace: stack);
      notice = ErrorDisplay.fromCode(_printErrorCode(error));
    }
  }

  /// Desconto em centavos no item. Dentro do limite do operador vale na hora; acima, devolve
  /// [DiscountNeed.release] e a tela pede o supervisor.
  /// [mode]: campo que a pessoa usou (percent, amount ou final_price), contado na central.
  DiscountNeed applyDiscount(CartLine line, int discountCents, {String? mode}) {
    final current = actor;
    if (current == null) return DiscountNeed.none;
    if (cart.locked) {
      _fail('FA900');
      return DiscountNeed.none;
    }
    // O item do PBM fica com o preço do programa: outro desconto só tirando o PBM.
    if (line.pbm != null) {
      _fail('FA800');
      return DiscountNeed.none;
    }
    try {
      final need = checkDiscount(line: line, discountCents: discountCents, operator: current, now: _clock());
      if (need == DiscountNeed.none) {
        line.setDiscount(discountCents, mode: mode);
        line.release = null;
        _clearPayments();
        notice = null;
      }
      notifyListeners();
      return need;
    } on PosException catch (error) {
      _fail(error.code);
      return DiscountNeed.none;
    }
  }

  /// O supervisor libera o desconto com o código e o PIN dele, e o motivo fica registrado.
  Future<bool> releaseDiscount(CartLine line, int discountCents, String code, String pin, String reason, {String? mode}) async {
    final current = actor;
    if (current == null || busy) return false;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      if (reason.trim().isEmpty) throw const PosException('FA978');
      final supervisor = await _supervisor(code, pin);
      checkSupervisor(line: line, discountCents: discountCents, operator: current, supervisor: supervisor, now: _clock());
      line.setDiscount(discountCents, mode: mode);
      line.release = (supervisorId: supervisor.id, supervisorName: supervisor.name, reason: reason.trim());
      _clearPayments();
      logger?.info('Desconto liberado por supervisor', fields: {'product_code': line.product.code, 'supervisor_code': supervisor.code});
      return true;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Cliente escolhido na busca: os dados completos ficam guardados no terminal.
  /// Cadastra o cliente na tela de vendas e já o escolhe para a venda. Devolve o código do erro
  /// (null quando deu certo): sem internet, FA984 (a venda segue sem cliente).
  Future<String?> createCustomer({
    String name = '',
    String document = '',
    String? phone,
    DateTime? birthDate,
    CompanyCustomer? company,
    String? email,
    Map<String, Object?>? address,
    bool cashbackConsent = false,
    bool marketingConsent = false,
    bool purchaseEmailConsent = false,
    bool whatsappConsent = false,
    String? authorizedBy,
  }) async {
    final service = customers;
    // Quem responde pelo cadastro: o supervisor que liberou, ou quem está no terminal (o vendedor no orçamento).
    final responsible = authorizedBy ?? actor?.id;
    if (service == null || responsible == null || busy) return 'FA000';
    if (authorizedBy == null && !can('pdv.customer_create')) {
      _fail('FA002');
      return 'FA002';
    }
    busy = true;
    notice = null;
    notifyListeners();
    String? id;
    try {
      String two(int value) => value.toString().padLeft(2, '0');
      id = await service.create(
        operatorId: responsible,
        name: name,
        document: document,
        phone: phone,
        birthDate: birthDate == null ? null : '${birthDate.year}-${two(birthDate.month)}-${two(birthDate.day)}',
        company: company,
        email: email,
        address: address,
        cashbackConsent: cashbackConsent,
        marketingConsent: marketingConsent,
        purchaseEmailConsent: purchaseEmailConsent,
        whatsappConsent: whatsappConsent,
      );
    } on ApiException catch (error) {
      final code = const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code;
      notice = ErrorDisplay.fromCode(code, traceId: error.traceId);
      return code;
    } finally {
      busy = false;
      notifyListeners();
    }
    await selectCustomer(id);
    return null;
  }

  /// Inclui ou altera um endereço ([kind] 'address') ou telefone ('phone') do cliente (com internet).
  /// Devolve null quando gravou, ou o código do erro (sem internet, FA984). O cliente da venda é
  /// atualizado com a lista nova.
  Future<String?> saveCustomerContact({
    required String customerId,
    required String kind,
    String? contactId,
    required Map<String, Object?> data,
    String? authorizedBy,
  }) async {
    final service = customers;
    final responsible = authorizedBy ?? actor?.id;
    if (service == null || responsible == null) return 'FA000';
    if (authorizedBy == null && !can('pdv.customer_create')) return 'FA002';
    try {
      await service.saveContact(customerId: customerId, operatorId: responsible, kind: kind, contactId: contactId, data: data);
    } on ApiException catch (error) {
      return const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code;
    }
    notifyListeners();
    return null;
  }

  /// Cadastro do cliente guardado aqui (nome, documento, nascimento, e-mail...), para a tela de
  /// correção. Null quando o caixa não tem o cliente.
  Map<String, Object?>? customerRecord(String customerId) => database.customerById(customerId);

  /// Consentimentos atuais do cliente (com internet). Devolve os consentimentos ou o código do erro
  /// (sem internet, FA984).
  Future<({Map<String, bool>? data, String? code})> customerConsents(String customerId, {String? authorizedBy}) async {
    final service = customers;
    final responsible = authorizedBy ?? actor?.id;
    if (service == null || responsible == null) return (data: null, code: 'FA000');
    if (authorizedBy == null && !can('pdv.customer_create')) return (data: null, code: 'FA002');
    try {
      return (data: await service.consents(customerId: customerId, operatorId: responsible), code: null);
    } on ApiException catch (error) {
      return (data: null, code: const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code);
    }
  }

  /// Corrige o cadastro do cliente (com internet). Devolve null quando gravou, ou o código do erro
  /// (sem internet, FA984). O cliente da venda em andamento passa a mostrar os dados novos.
  Future<String?> updateCustomer({required String customerId, required Map<String, Object?> data, String? authorizedBy}) async {
    final service = customers;
    final responsible = authorizedBy ?? actor?.id;
    if (service == null || responsible == null) return 'FA000';
    if (authorizedBy == null && !can('pdv.customer_create')) return 'FA002';
    final previousDocument = customerInvoiceDocument(database, customerId);
    try {
      await service.update(customerId: customerId, operatorId: responsible, data: data);
    } on ApiException catch (error) {
      return const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code;
    }
    final saved = database.customerById(customerId);
    if (saved != null && cart.customer?.id == customerId) {
      cart.customer = SaleCustomer.fromData(customerId, saved.cast<String, dynamic>());
      // O documento da nota que veio do cadastro acompanha a correção; o digitado à mão fica.
      if (cart.invoiceDocument == previousDocument) cart.invoiceDocument = customerInvoiceDocument(database, customerId);
      reprice();
    }
    notifyListeners();
    return null;
  }

  /// Endereços e telefones do cliente guardados aqui (o principal primeiro).
  ({List<Map<String, Object?>> addresses, List<Map<String, Object?>> phones, List<Map<String, Object?>> socials}) customerContacts(String customerId) {
    final saved = database.customerById(customerId);
    List<Map<String, Object?>> list(String key) =>
        [for (final item in (saved?[key] as List?) ?? const []) (item as Map).cast<String, Object?>()];
    return (addresses: list('addresses'), phones: list('phones'), socials: list('socials'));
  }

  /// Busca os dados públicos do CNPJ para o cadastro de pessoa jurídica (com internet). Devolve os
  /// dados ou o código do erro: sem internet, FA984; CNPJ não encontrado, FA907.
  Future<({CompanyCustomer? data, String? code})> lookupCnpj(String cnpj, {String? authorizedBy}) async {
    final service = customers;
    final responsible = authorizedBy ?? actor?.id;
    if (service == null || responsible == null) return (data: null, code: 'FA000');
    if (authorizedBy == null && !can('pdv.customer_create')) return (data: null, code: 'FA002');
    try {
      return (data: await service.lookupCnpj(operatorId: responsible, cnpj: cnpj), code: null);
    } on ApiException catch (error) {
      return (data: null, code: const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code);
    }
  }

  Future<void> selectCustomer(String id) async {
    final service = customers;
    if (service == null || busy) return;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final data = await service.select(id);
      cart.customer = SaleCustomer.fromData(id, data);
      // O CPF (ou CNPJ) do cadastro já vai na nota, se a venda ainda não tem um.
      cart.invoiceDocument ??= customerInvoiceDocument(database, id);
      cart.fiscalModel = _defaultFiscalModel();
      // Cliente novo: o cashback do anterior não vale; reservas dele são liberadas.
      _releaseCashback(cart.payments.where((payment) => payment.method == PaymentMethod.cashback));
      cart.payments.removeWhere((payment) => payment.method == PaymentMethod.cashback);
      saleCashback = null;
      reprice();
    } on ApiException catch (error) {
      notice = ErrorDisplay.fromCode(error.code, traceId: error.traceId);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// CPF ou CNPJ na nota, a qualquer momento antes de fechar a venda. Vazio ou null tira. Devolve o
  /// código do erro (FA902: dígitos errados) ou null. [asked]: a pergunta do pagamento foi respondida.
  String? setInvoiceDocument(String? value) {
    final clean = (value ?? '').replaceAll(RegExp(r'[^0-9A-Za-z]'), '').toUpperCase();
    if (clean.isNotEmpty && !(clean.length == 11 ? isValidCpf(clean) : isValidCnpj(clean))) return 'FA902';
    cart.invoiceDocument = clean.isEmpty ? null : clean;
    cart.invoiceDocumentAsked = true;
    notifyListeners();
    return null;
  }

  /// A venda vai para o pagamento sem documento na nota e ninguém respondeu ainda: o PDV pergunta
  /// "CPF na nota?" (aqui e no tablet). Só no caixa, na NFC-e.
  bool get asksInvoiceDocument =>
      paying && !quoteMode && screen != 'self_service' && cart.fiscalModel == '65' && cart.invoiceDocument == null && !cart.invoiceDocumentAsked;

  /// Respondeu "sem CPF": não pergunta de novo nesta venda.
  void skipInvoiceDocument() {
    if (cart.invoiceDocumentAsked) return;
    cart.invoiceDocumentAsked = true;
    notifyListeners();
  }

  void clearCustomer() {
    if (cart.locked && cart.customer != null) return _fail('FA900');
    cart.customer = null;
    cart.fiscalModel = '65';
    saleCashback = null;
    _releaseCashback(cart.payments.where((payment) => payment.method == PaymentMethod.cashback));
    cart.payments.removeWhere((payment) =>
        payment.method == PaymentMethod.agreement || payment.method == PaymentMethod.storeCredit || payment.method == PaymentMethod.cashback);
    reprice();
    notifyListeners();
  }

  /// Quem vê o custo médio na janela do desconto: com a permissão, nunca no autoatendimento.
  bool get canSeeCost => screen != 'self_service' && actor != null && can(viewCostPermission);

  /// Últimas 10 vendas do produto: da filial pela central; sem internet (ou central com erro ou
  /// demorando), as deste caixa, com [local] marcado para a tela avisar.
  Future<({List<ProductSaleRow> rows, bool local})> loadProductSales(SaleProduct product) async {
    final lookup = productSales;
    final user = actor;
    if (lookup != null && user != null) {
      try {
        final rows = await lookup(product.id, user.id).timeout(const Duration(seconds: 5));
        return (rows: [for (final row in rows) ProductSaleRow.fromCentral(row)], local: false);
      } on Object catch (error) {
        logger?.info('Últimas vendas do produto pela central falharam; usando as do caixa',
            fields: {'error': error is ApiException ? error.code : error.runtimeType.toString()});
      }
    }
    return (rows: database.localProductSales(product.id), local: true);
  }

  /// Quem vê os preços da concorrência: o operador com a permissão, nunca no autoatendimento.
  bool get canSeeCompetitorPrices =>
      competitorPrices != null && screen != 'self_service' && actor != null && can(competitorPricesPermission);

  /// Preços da concorrência do produto (com internet). Sem internet, ApiException FA984; os outros erros
  /// vêm com o código da central.
  Future<Map<String, dynamic>> loadCompetitorPrices(SaleProduct product) async {
    final lookup = competitorPrices;
    final user = actor;
    if (lookup == null || user == null) throw const ApiException('FA002');
    try {
      return await lookup(product.id, user.id);
    } on ApiException catch (error) {
      if (const {'FA001', 'FA008', 'FA009'}.contains(error.code)) throw const ApiException('FA984');
      rethrow;
    }
  }

  /// Estoque nas filiais; sem internet, FA984.
  Future<List<Map<String, dynamic>>?> stockElsewhere(SaleProduct product) async {
    final lookup = networkStock;
    if (lookup == null) return null;
    try {
      return await lookup(product.id);
    } on ApiException catch (error) {
      _fail(const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA984' : error.code);
      return null;
    }
  }

  /// Permissão de excluir ou diminuir um item nesta tela; null no orçamento, que é livre.
  String? itemPermission(ItemChange change) => switch (screen) {
    // O peso só é confirmado no autoatendimento.
    'cashier' when change == ItemChange.weigh => null,
    'quote' => null,
    'self_service' => 'pdv.self_service_item_${change.name}',
    _ => 'pdv.sale_item_${change.name}',
  };

  /// Excluir (ou diminuir) este item pede código e PIN? No autoatendimento, sempre: quem está na tela
  /// é o cliente. No caixa, só quando quem está no terminal não tem a permissão. A taxa de entrega não
  /// é produto: sai livre.
  bool itemNeedsRelease(ItemChange change, CartLine line) {
    final permission = itemPermission(change);
    if (permission == null || line.deliveryFee) return false;
    return screen == 'self_service' || !can(permission);
  }

  /// Supervisor libera a exclusão ou a redução (no autoatendimento, quem abriu o turno também pode).
  Future<LocalUser?> authorizeItemChange(ItemChange change, String code, String pin) =>
      authorize(itemPermission(change)!, code, pin, allowSelf: screen == 'self_service');

  void _recordItemChange(ItemChange change, CartLine line, {required int previousMilli, required int quantityMilli, LocalUser? releasedBy}) {
    if (line.deliveryFee) return;
    _recordChange(change, line.product, line.unitPriceCents, previousMilli: previousMilli, quantityMilli: quantityMilli, releasedBy: releasedBy);
  }

  /// Registro do item excluído ou diminuído e do peso confirmado, para a central (sem dados do cliente).
  void _recordChange(ItemChange change, SaleProduct product, int unitPriceCents, {required int previousMilli, required int quantityMilli, LocalUser? releasedBy}) {
    final responsible = actor ?? releasedBy;
    if (itemPermission(change) == null || responsible == null) return;
    database.enqueue('item_change', {
      'id': const Uuid().v7(),
      'screen': screen,
      'action': change.name,
      'product_id': product.id,
      'previous_quantity': previousMilli / 1000,
      'quantity': quantityMilli / 1000,
      'amount': lineGrossCents(unitPriceCents, (previousMilli - quantityMilli).abs()) / 100,
      'user_id': responsible.id,
      'authorized_by': releasedBy == null || releasedBy.id == responsible.id ? null : releasedBy.id,
      'changed_at': _clock().toUtc().toIso8601String(),
    }, now: _clock());
    logger?.info(switch (change) {
      ItemChange.remove => 'Item excluído da venda',
      ItemChange.reduce => 'Quantidade do item diminuída',
      ItemChange.weigh => 'Peso do item confirmado',
    }, fields: {
      'screen': screen,
      'product_code': product.code,
      'previous_quantity': previousMilli / 1000,
      'quantity': quantityMilli / 1000,
      if (releasedBy != null) 'supervisor_code': releasedBy.code,
    });
  }

  /// [releasedBy]: quem liberou a redução, quando quem está no terminal não pode sozinho.
  void setQuantity(CartLine line, int quantityMilli, {LocalUser? releasedBy}) {
    if (cart.locked) return _fail('FA900');
    if (quantityMilli <= 0) return _fail('FA975');
    final previous = line.quantityMilli;
    if (quantityMilli < previous && releasedBy == null && itemNeedsRelease(ItemChange.reduce, line)) return _fail('FA757');
    final heavier = line.product.soldByWeight && quantityMilli > previous && weightNeedsRelease;
    if (heavier && releasedBy == null) return _fail('FA757');
    // Controlado com lote: a nova quantidade precisa caber no saldo do lote.
    final batch = line.controlled?.batch;
    if (batch != null) {
      final local = database.batchesOf(line.product.id).where((row) => row.id == batch.id).firstOrNull;
      final others = cart.quantityOfBatch(batch.id) - line.quantityMilli;
      if (local == null || local.quantityMilli - others < quantityMilli) return _fail('FA988');
    }
    final extra = quantityMilli - line.quantityMilli;
    final short = extra > 0 && _stockShort(line.product, extra);
    // Pacote já conferido que foi pesado de novo continua conferido.
    if (line.product.soldByWeight && line.checkedMilli != null && line.uncheckedMilli == 0) line.checkedMilli = quantityMilli;
    line.quantityMilli = quantityMilli;
    _lastProductId = line.product.id;
    if (heavier) {
      _recordItemChange(ItemChange.weigh, line, previousMilli: previous, quantityMilli: quantityMilli, releasedBy: releasedBy);
    }
    if (quantityMilli < previous) {
      _recordItemChange(ItemChange.reduce, line, previousMilli: previous, quantityMilli: quantityMilli, releasedBy: releasedBy);
    }
    if (short) {
      final user = actor;
      if (!stockReleaseAlwaysAsks && user != null && user.can('sales.zero_stock_release')) {
        line.needsStockRelease = false;
        line.zeroStockRelease = (
          supervisorId: user.id,
          supervisorName: user.name,
          minutesOffline: _offlineMinutes,
          stockMilli: line.product.stockMilli,
        );
      } else {
        // Sem a permissão: o item espera a liberação (botão "Liberar estoque negativo") antes de fechar.
        line.zeroStockRelease = null;
        line.needsStockRelease = true;
        info = '${line.product.name}: o estoque fica negativo e precisa de liberação.';
      }
    }
    reprice();
    notifyListeners();
  }

  /// [releasedBy]: quem liberou a exclusão, quando quem está no terminal não pode sozinho.
  void remove(CartLine line, {LocalUser? releasedBy}) {
    if (cart.locked) return _fail('FA900');
    if (!cart.lines.contains(line)) return;
    if (releasedBy == null && itemNeedsRelease(ItemChange.remove, line)) return _fail('FA757');
    _recordItemChange(ItemChange.remove, line, previousMilli: line.quantityMilli, quantityMilli: 0, releasedBy: releasedBy);
    if (pendingControlled?.line == line) {
      pendingControlled = null;
      _payAfterControlled = false;
      _quoteAfterControlled = null;
    }
    cart.lines.remove(line);
    _clearPayments();
    reprice();
    notifyListeners();
  }

  /// Finalizar: antes do pagamento, a receita (ou a liberação) de cada controlado, um por vez.
  /// Itens que vieram de orçamento sem estoque e ainda esperam a liberação.
  List<CartLine> get linesNeedingStockRelease => [for (final line in cart.lines) if (line.needsStockRelease) line];

  /// Libera de uma vez os itens sem estoque que vieram dos orçamentos (código e PIN de quem tem
  /// "Vender com estoque negativo"). Devolve true quando liberou.
  Future<bool> releasePendingStock(String code, String pin) async {
    final lines = linesNeedingStockRelease;
    if (lines.isEmpty || busy) return false;
    final supervisor = await authorize('sales.zero_stock_release', code, pin, allowSelf: true);
    if (supervisor == null) return false;
    for (final line in lines) {
      line.needsStockRelease = false;
      line.zeroStockRelease = (
        supervisorId: supervisor.id,
        supervisorName: supervisor.name,
        minutesOffline: _offlineMinutes,
        stockMilli: line.product.stockMilli,
      );
    }
    logger?.warn('Venda com estoque negativo liberada', fields: {'items': lines.length, 'supervisor_code': supervisor.code});
    notice = null;
    notifyListeners();
    return true;
  }

  void startPayment() {
    if (cart.isEmpty) return;
    if (linesNeedingStockRelease.isNotEmpty) return _fail('FA760');
    if (checkoutBlocks) return _fail('FA711');
    if (controlledWithoutRelease.isNotEmpty) {
      _payAfterControlled = true;
      notice = null;
      _nextControlled();
      notifyListeners();
      return;
    }
    // Pagar na entrega: fecha com a forma combinada, sem passar pela tela de pagamento.
    if (cart.delivery?.onDelivery ?? false) {
      cancelSplit();
      unawaited(finishOnDelivery());
      return;
    }
    paying = true;
    notice = null;
    notifyListeners();
  }

  void backToItems() {
    paying = false;
    marginPending = false;
    // Conta dividida: quem já pagou continua pago (pode ter mudado um item); sem divisão, como sempre.
    if (cart.splitCount == null) _clearPayments();
    notifyListeners();
  }

  /// Dividir a conta: com itens, fora do orçamento e sem a entrega que fecha a venda sozinha.
  bool get canSplit =>
      !quoteMode && session != null && !cart.isEmpty && !finishesByDelivery && !(cart.delivery?.onDelivery ?? false);

  /// A vez na conta dividida (null: sem divisão).
  SplitTurn? get splitTurn => splitTurnOf(cart);

  /// Quanto falta da pessoa da vez se ela pagar nesta forma (o desconto da forma já conta).
  int splitLeftIfPaidWith(PaymentMethod method) {
    final remaining = remainingIfPaidWith(method);
    final turn = splitTurnOf(cart, totalCents: remaining + cart.paidCents);
    if (turn == null || turn.last) return remaining;
    return turn.leftCents < remaining ? turn.leftCents : remaining;
  }

  /// Divide a conta em [people] partes iguais e vai para o pagamento da primeira pessoa. Continua
  /// uma venda e uma nota só.
  bool startSplit(int people) {
    if (!canSplit || people < splitMinPeople || people > splitMaxPeople || cart.remainingCents < people) return false;
    cart.splitCount = people;
    if (paying) {
      notice = null;
      notifyListeners();
    } else {
      startPayment();
    }
    return true;
  }

  /// Cancela a divisão: o que já foi pago fica como pagamento normal e o saldo segue como sempre.
  void cancelSplit() {
    if (cart.splitCount == null) return;
    cart.splitCount = null;
    for (final payment in cart.payments) {
      payment
        ..splitPart = null
        ..splitOf = null
        ..splitClosed = false;
    }
    notifyListeners();
  }

  /// Quanto do limite do convênio o cliente ainda tem neste terminal: limite menos o usado que a
  /// central mandou, as vendas no convênio que ela ainda não conhece e o que já está no carrinho.
  /// Null quando o cliente não tem este convênio.
  int? agreementAvailableCents(String agreementId) {
    final customer = cart.customer;
    if (customer == null) return null;
    final agreement = customer.agreements.where((a) => a['agreement_id'] == agreementId).firstOrNull;
    if (agreement == null) return null;
    final limit = (((agreement['credit_limit'] as num?) ?? 0) * 100).round();
    final used = (((agreement['used'] as num?) ?? 0) * 100).round();
    final inCart = cart.payments
        .where((p) => p.method == PaymentMethod.agreement && p.agreementId == agreementId)
        .fold(0, (sum, p) => sum + p.amountCents);
    return limit - used - database.pendingAgreementCents(customer.id, agreementId) - inCart;
  }

  void addPayment(Payment payment) {
    if (payment.amountCents <= 0) return _fail('FA972');
    if (payment.method == PaymentMethod.agreement && cart.customer == null) return _fail('FA983');
    if (payment.method == PaymentMethod.agreement) {
      final available = agreementAvailableCents(payment.agreementId ?? '');
      if (available != null && payment.amountCents > available) return _fail('FA859');
    }
    if (payment.method == PaymentMethod.storeCredit) {
      try {
        if (creditNeedsRelease(payment.amountCents) && payment.creditRelease == null) throw const PosException('FA845');
        _checkCreditPayment(payment.amountCents, payment.installments?.length ?? 0);
      } on PosException catch (error) {
        return _fail(error.code);
      }
    }
    if (payment.method == PaymentMethod.returnCredit) {
      final returnId = payment.returnId;
      final balance = payment.creditBalanceCents;
      if (returnId == null || balance == null) return _fail('FA872');
      if (cart.creditInCart(returnId) + payment.amountCents > balance) return _fail('FA873');
    }
    reprice();
    // Conta dividida: o pagamento é da pessoa da vez. No dinheiro acima da parte (menos a última),
    // lança só a parte e o troco dela sai na hora; o que ela entregou fica para a tela e o comprovante.
    final turn = splitTurn;
    if (turn != null) {
      final left = splitLeftIfPaidWith(payment.method);
      if (!turn.last && payment.method == PaymentMethod.cash && left > 0 && payment.amountCents > left) {
        payment = payment.withAmount(left, receivedCents: payment.amountCents);
      }
      payment
        ..splitPart = turn.person
        ..splitOf = turn.of
        ..splitClosed = payment.amountCents >= left;
    }
    cart.payments.add(payment);
    // Desconto pela forma de pagamento (ou pelo convênio) passa a valer com o pagamento lançado.
    applyAutoDiscounts();
    notice = null;
    notifyListeners();
  }

  void removePayment(Payment payment) {
    if (payment.method == PaymentMethod.cashback) _releaseCashback([payment]);
    cart.payments.remove(payment);
    // Conta dividida: tirou um pagamento da pessoa, ela volta a ter a parte em aberto.
    if (payment.splitPart != null) {
      for (final other in cart.payments) {
        if (other.splitPart == payment.splitPart) other.splitClosed = false;
      }
    }
    reprice();
    notifyListeners();
  }

  /// Margem da venda em andamento, pela mesma conta da central. Só o caixa usa: nada disto aparece
  /// para o operador.
  SaleMargin get _margin => saleMargin([
    for (final line in cart.lines)
      (
        totalCents: line.totalCents,
        pbmDiscountCents: line.pbm == null ? 0 : line.discountCents,
        quantityMilli: line.quantityMilli,
        costMicros: line.product.costMicros,
      ),
  ], database.minMarginBp);

  /// Permissão de ver a cor da lucratividade do item.
  static const profitPermission = 'pdv.profit_indicator';

  /// A cor da lucratividade aparece? Só com as faixas da filial, para quem tem a permissão, e nunca
  /// no autoatendimento (quem está na tela é o cliente).
  bool get showsProfit => screen != 'self_service' && database.profitBands != null && can(profitPermission);

  /// Descontos automáticos de cada item se a venda fosse paga à vista (em dinheiro), com o cliente, o
  /// cupom e os itens de agora. [extra]: um produto a mais, fora da venda (a busca), que vem por último.
  List<LineDiscount> _cashDiscounts([DiscountLine? extra]) =>
      calculateDiscounts(database.discountRules, [..._discountLines, ?extra], _discountContext(methods: const ['cash']));

  /// Cores da lucratividade dos itens da venda, na ordem deles (null: sem cor). Compara o custo médio
  /// com o preço à vista: o preço do item menos os descontos automáticos de quem paga em dinheiro e o
  /// desconto dado no caixa. O desconto do PBM não entra (como na margem mínima) e a taxa de entrega
  /// não tem cor. Só a cor sai daqui: o custo e a margem não aparecem para o operador.
  List<String?> get lineProfitBands {
    if (!showsProfit || cart.lines.isEmpty) return List.filled(cart.lines.length, null);
    final bands = database.profitBands;
    final cash = _cashDiscounts();
    return [
      for (var index = 0; index < cart.lines.length; index += 1)
        () {
          final line = cart.lines[index];
          if (line.deliveryFee) return null;
          final automatic = line.pbm == null ? cash[index].totalCents : 0;
          final price = line.grossCents - math.min<int>(line.grossCents, automatic + line.manualDiscountCents + line.couponDiscountCents + line.dvaDiscountCents);
          return profitBand(priceCents: price, quantityMilli: line.quantityMilli, costMicros: line.product.costMicros, bands: bands);
        }(),
    ];
  }

  /// Cor da lucratividade de 1 unidade do produto, antes de entrar na venda (busca e dados do
  /// produto): o preço à vista com os descontos automáticos que valeriam nesta venda.
  String? profitBandFor(SaleProduct product) {
    final price = product.priceCents;
    if (!showsProfit || price == null || price <= 0) return null;
    final discount = _cashDiscounts(DiscountLine(
      line: cart.lines.length + 1,
      quantityMilli: 1000,
      unitPriceCents: price,
      subject: product.discountSubject.isEmpty ? {'id': product.id} : product.discountSubject,
    )).last.totalCents;
    return profitBand(
      priceCents: price - math.min(price, discount),
      quantityMilli: 1000,
      costMicros: product.costMicros,
      bands: database.profitBands,
    );
  }

  /// A venda está abaixo da margem mínima e espera a liberação de outra pessoa (painel aberto).
  bool marginPending = false;

  /// O painel da liberação fica aberto enquanto a venda continuar abaixo do mínimo.
  bool get marginBlocked => marginPending && _margin.below;

  /// Confere a margem mínima antes de gravar. Abaixo do mínimo: vale a liberação já dada (se a venda
  /// não piorou depois dela); sem liberação, abre o painel ou, na loja que não aceita, só avisa.
  bool _marginCleared() {
    final margin = _margin;
    final release = cart.marginRelease;
    if (!margin.below) {
      cart.marginRelease = null;
      marginPending = false;
      return true;
    }
    if (release != null && margin.marginBp! >= release.marginBp) return true;
    cart.marginRelease = null;
    marginPending = database.minMarginRelease;
    _fail(marginPending ? 'FA557' : 'FA558');
    return false;
  }

  /// Libera a venda abaixo da margem mínima: código e PIN (ou câmera, ou à distância) de outra
  /// pessoa com a permissão. Liberada, a venda segue de onde parou.
  Future<void> releaseMargin(String code, String pin) async {
    if (!marginPending || busy) return;
    final supervisor = await authorize('sales.margin_release', code, pin);
    if (supervisor == null) return;
    // Quem abriu o turno não libera a própria venda (no autoatendimento não há operador na tela).
    if (supervisor.id == operator?.id) return _fail('FA982');
    final margin = _margin;
    if (margin.marginBp != null) {
      cart.marginRelease = (supervisorId: supervisor.id, supervisorName: supervisor.name, marginBp: margin.marginBp!);
    }
    marginPending = false;
    notice = null;
    logger?.warn('Venda abaixo da margem mínima liberada', fields: {'supervisor_code': supervisor.code});
    notifyListeners();
    if (paying) {
      await finish();
    } else {
      await finishOnDelivery();
    }
  }

  /// Fecha o painel da margem sem liberar: o operador revê os descontos ou os itens.
  void cancelMarginRelease() {
    marginPending = false;
    notice = null;
    notifyListeners();
  }

  /// Grava a venda (com a outbox, numa transação) e imprime. Falha na impressão não desfaz a venda.
  Future<void> finish() async {
    final current = operator;
    final open = session;
    if (current == null || open == null || busy) return;
    if (!_marginCleared()) return;
    busy = true;
    notifyListeners();
    try {
      final now = _clock();
      final draft = buildSale(
        cart: cart,
        session: open,
        operator: current,
        number: database.nextSaleNumber,
        terminalNumber: terminalNumber() ?? 0,
        now: now,
        saleId: cart.pbm?.confirmedSaleId,
      );
      final saleId = draft.payload['id']! as String;
      if (!await _confirmPbm(saleId)) return;
      final LocalNfce? document;
      String? noticeCode;
      if (cart.fiscalModel == '55') {
        // NF-e de venda: emitida antes de gravar. Sem comunicação com a Sefaz ou recusada, a venda
        // continua aberta: o operador tenta de novo ou troca para NFC-e.
        final emitter = nfce;
        if (emitter == null || !nfeAvailable) throw const PosException('FA784');
        final outcome = await emitter.emitNfe(saleId: saleId, cart: cart);
        if (outcome.blocked) {
          notice = ErrorDisplay.fromCode(outcome.blockCode!);
          if (outcome.blockCode == 'FA782' && outcome.detail != null) notice = notice!.withDetail('Sefaz: ${outcome.detail}');
          return;
        }
        database.saveSale(draft.payload, code: draft.code, itemRows: draft.itemRows, now: now);
        document = outcome.nfe;
        noticeCode = outcome.noticeCode;
      } else {
        database.saveSale(draft.payload, code: draft.code, itemRows: draft.itemRows, now: now);
        // NFC-e: emitida direto na Sefaz depois de a venda estar guardada. O que der errado vira
        // aviso, e a venda fica com a nota pendente.
        final emitted = await nfce?.emit(saleId: saleId, cart: cart);
        document = emitted?.nfce;
        noticeCode = emitted?.noticeCode;
        // Sem nota: o motivo sobe para a central e aparece na venda da retaguarda (NFC-e desligada,
        // venda só de serviço, sem certificado, dado fiscal que falta). Nada de dado pessoal.
        final emitter = nfce;
        if (document == null && emitter != null) {
          final (String code, String? detail) = emitted == null
              ? (!emitter.enabled ? 'FA730' : 'FA695', null)
              : (emitted.noticeCode ?? 'FA000', emitted.detail);
          database.enqueue('nfce_pending', {'sale_id': saleId, 'code': code, 'detail': ?detail}, now: now);
        }
      }
      if (document != null) database.saveNfce(document, now: now);
      // CPF ou CNPJ na nota: sobe à parte, logo depois da venda.
      if (cart.invoiceDocument case final invoiceDocument?) {
        database.enqueue('sale_invoice_document', {'sale_id': saleId, 'document': invoiceDocument}, now: now);
      }
      // Conferência do orçamento: sobe depois da venda, para a auditoria.
      if (cart.checkout && cart.quoteId != null) {
        database.enqueue('sale_checkout', cart.checkoutPayload(saleId, operatorId: current.id, now: now), now: now);
      }
      // Entrega: sobe logo depois da venda e a central manda ao Flow.
      final delivery = cart.delivery;
      if (delivery != null) {
        database.enqueue('sale_delivery', delivery.payload(saleId), now: now);
        // Pagar na entrega: o dinheiro não está na gaveta (a baixa é na volta do entregador), e o troco
        // que o entregador leva sai dela agora.
        if (delivery.onDelivery) {
          database.markPaymentsOnDelivery(saleId);
          final changeOut = (delivery.changeForCents ?? 0) - delivery.plannedCashCents;
          if (changeOut > 0) database.addDeliveryCash(open.id, kind: 'change_out', cents: changeOut);
        }
      }
      final lines = buildReceipt(
        fiscal: database.fiscal,
        saleCode: draft.code,
        soldAt: now,
        customer: cart.customer,
        operatorName: current.name,
        cart: cart,
        terminalNumber: terminalNumber() ?? 0,
        cashbackEarnedCents: cashbackEarnEstimateCents,
        pbm: cart.pbm == null ? null : (programName: cart.pbm!.programName, beneficiary: cart.pbm!.beneficiaryMasked,
            externalId: cart.pbm!.externalId, benefitCents: cart.pbmBenefitCents),
        cashbackWaitingDays: saleCashback?.waitingDays ?? 0,
        nfce: document,
      );
      // Cupom do cashback: o cliente ganhou ou usou nesta venda.
      final cashbackEarned = cashbackEarnEstimateCents;
      final cashbackUsed = cashbackInCartCents;
      final cashbackLines = cart.customer != null && (cashbackEarned > 0 || cashbackUsed > 0)
          ? buildCashbackReceipt(
              saleCode: draft.code,
              soldAt: now,
              customerName: cart.customer!.name,
              earnedCents: cashbackEarned,
              usedCents: cashbackUsed,
              balanceCents: saleCashback?.availableCents,
              waitingDays: saleCashback?.waitingDays ?? 0,
              validityDays: saleCashback?.validityDays ?? 90,
            )
          : null;
      saleCashback = null;
      // Forma de pagamento que pede o cupom de conferência: montado aqui (a venda ainda não subiu).
      final checkCouponLines = _autoCheckCoupon
          ? buildSaleCheckCoupon(_checkCouponData(saleId: saleId, saleCode: draft.code, soldAt: now, document: document))
          : null;
      lastSale = CompletedSale(
        code: draft.code,
        totalCents: cart.totalCents,
        changeCents: cart.changeCents,
        lines: lines,
        saleId: saleId,
        cashbackLines: cashbackLines,
        checkCouponLines: checkCouponLines,
      );
      lastSaleCanceled = false;
      // Decidido antes de limpar a venda: depende das formas de pagamento usadas.
      final receiptPrint = _receiptPrintMode;
      logger?.info('Venda concluída', fields: {'sale_code': draft.code, 'items': cart.lines.length});
      // O cliente autorizou: a central manda a nota quando a Sefaz autorizar. Por WhatsApp, só se a
      // filial envia e a nota saiu (autorizada ou em contingência); o final do telefone não vai ao log.
      final emailTo = document == null ? null : cart.customer?.purchaseEmailTo;
      final whatsappEnd = (document?.printable ?? false) && database.saleWhatsapp ? cart.customer?.whatsappPhoneEnd : null;
      final earnedAsk = _earnedAsk(saleId);
      // Cupom na venda que não chegou à compra mínima: volta a ficar livre.
      if (cart.couponDiscountCents == 0) _dropSaleCoupon();
      // As verbas DVA usadas ficam para a venda confirmar; a que não descontou nada volta para a loja.
      _dvaHeld.removeAll([for (final part in cart.dvaAmounts) if (part.cents > 0) part.dva.reservationId]);
      cart.clear();
      _lockForNextSeller();
      paying = false;
      info = document?.authorized ?? false
          ? 'Venda ${draft.code} concluída. ${document!.isNfe ? 'NF-e' : 'NFC-e'} ${document.number} autorizada.'
          : 'Venda ${draft.code} concluída.';
      if (delivery != null) info = '$info Entrega a caminho do Flow.';
      final destinations = [
        if (emailTo != null) 'por e-mail para $emailTo',
        if (whatsappEnd != null) 'por WhatsApp para o final $whatsappEnd',
      ];
      if (destinations.isNotEmpty) info = '$info A nota vai ${destinations.join(' e ')}.';
      if (noticeCode != null) notice = ErrorDisplay.fromCode(noticeCode);
      onSaleSaved?.call();
      // Só com a venda já fora da tela e do que fica guardado: a espera pela central não a põe em risco.
      _earnedPending = earnedAsk;
      if (earnedAsk != null) {
        notifyListeners();
        await _loadEarned(soldAt: now);
      }
      final danfe = document != null && document.isNfe && document.authorized ? document : null;
      _receiptAsk = null;
      switch (receiptPrint) {
        case ReceiptPrintMode.automatic:
          await _print(lastSale!);
          if (danfe != null) await printDanfe(danfe);
        case ReceiptPrintMode.ask:
          // O cupom de conferência não depende da resposta: a forma marcada imprime sempre.
          await _print(lastSale!, receipt: false);
          // A tela pergunta ao operador e responde por answerReceiptPrint.
          _receiptAsk = (sale: lastSale!, danfe: danfe);
        case ReceiptPrintMode.none:
          logger?.info('Cupom não impresso: a forma de pagamento não imprime', fields: {'sale_code': draft.code});
          await _print(lastSale!, receipt: false);
      }
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Conclui o orçamento: grava, põe na outbox e imprime o cupom (se pedido). A plaquinha é opcional,
  /// mas sem ela o cupom sai sempre.
  Future<bool> finishQuote({int? cardNumber, bool printCoupon = true}) async {
    if (linesNeedingStockRelease.isNotEmpty) {
      _fail('FA760');
      return false;
    }
    if (!quoteMode || busy) return false;
    // Filial com plaquinhas cadastradas: só as ligadas valem.
    final cards = database.quoteCards;
    if (cardNumber != null && cards != null && !cards.any((card) => card.number == cardNumber)) {
      _fail('FA297');
      return false;
    }
    // Controlado sem receita: pede agora (como no caixa) e termina o orçamento depois.
    if (controlledWithoutRelease.isNotEmpty) {
      _quoteAfterControlled = (cardNumber: cardNumber, printCoupon: printCoupon);
      notice = null;
      _nextControlled();
      notifyListeners();
      return false;
    }
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final now = _clock();
      final draft = buildQuote(
        cart: cart,
        number: database.nextQuoteNumber,
        terminalNumber: terminalNumber() ?? 0,
        now: now,
        cardNumber: cardNumber,
      );
      database.saveQuote(draft.payload, code: draft.code, now: now);
      // A entrega vai junto: o caixa recebe ao puxar o orçamento.
      final quoteDelivery = cart.delivery;
      if (quoteDelivery != null) {
        database.enqueue('quote_delivery', quoteDelivery.quotePayload(draft.payload['id']! as String), now: now);
      }
      final local = now.toLocal();
      final validUntil = DateTime(local.year, local.month, local.day).add(Duration(days: database.quoteValidityDays));
      final lines = buildQuoteReceipt(
        fiscal: database.fiscal,
        quoteCode: draft.code,
        quotedAt: now,
        validUntil: validUntil,
        cart: cart,
        cardNumber: cardNumber,
      );
      lastQuote = CompletedSale(code: draft.code, totalCents: cart.totalCents, changeCents: 0, lines: lines);
      logger?.info('Orçamento concluído', fields: {
        'quote_code': draft.code,
        'items': cart.lines.length,
        'seller_code': cart.seller?.code,
        'card': cardNumber != null,
      });
      cart.clear();
      _lockForNextSeller();
      info = cardNumber == null
          ? 'Orçamento ${draft.code} concluído.'
          : 'Orçamento ${draft.code} concluído na plaquinha $cardNumber.';
      onSaleSaved?.call();
      if (printCoupon || cardNumber == null) await _print(lastQuote!);
      return true;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Tela do terminal para as permissões do PDV: orçamento, caixa ou autoatendimento.
  String get screen => quoteMode ? 'quote' : (database.terminalProfile == 'self_service' ? 'self_service' : 'cashier');

  /// Permissão de descartar a venda em andamento nesta tela.
  String get discardPermission => switch (screen) {
    'quote' => 'pdv.quote_clear',
    'self_service' => 'pdv.self_service_cancel',
    _ => 'pdv.sale_cancel',
  };

  /// Nome do botão de descartar: "Limpar tela" no orçamento, "Cancelar venda" no caixa e no autoatendimento.
  String get discardLabel => quoteMode ? 'Limpar tela' : 'Cancelar venda';

  /// Quem está no terminal (operador ou vendedor) pode fazer sozinho?
  bool can(String permission) => actor?.can(permission) ?? false;

  /// O descarte pede código e PIN? No autoatendimento, sempre: quem está na tela é o cliente, não
  /// quem abriu o turno. Nas outras telas, só quando quem está no terminal não tem a permissão.
  bool get discardNeedsRelease => screen == 'self_service' || !can(discardPermission);

  /// Quem liberou à distância e ainda não foi usado: vale para a próxima conferência de supervisor.
  LocalUser? _remoteSupervisor;

  /// O caixa pode pedir liberação à distância? Precisa da central e de alguém no terminal; no
  /// autoatendimento não (quem está na tela é o cliente).
  bool get canRequestRemoteRelease => releaseCall != null && actor != null && screen != 'self_service';

  /// Chamada da liberação à distância. Devolve a resposta ou o código do erro (sem internet: FA541).
  Future<({Map<String, dynamic>? data, String? code})> remoteReleaseRequest(String path, [Map<String, Object?>? body]) async {
    final call = releaseCall;
    final user = actor;
    if (call == null || user == null) return (data: null, code: 'FA541');
    try {
      final json = await call(path, body == null ? null : {...body, 'operatorId': user.id});
      return json is Map<String, dynamic> ? (data: json, code: null) : (data: null, code: 'FA000');
    } on ApiException catch (error) {
      return (data: null, code: const {'FA001', 'FA008', 'FA009'}.contains(error.code) ? 'FA541' : error.code);
    }
  }

  /// Quem liberou à distância, pelos dados deste caixa (as permissões e os limites são conferidos
  /// de novo aqui). Null quando a pessoa ainda não desceu para o terminal.
  LocalUser? remoteReleaser(String id) => database.userById(id);

  /// Guarda quem liberou à distância para a próxima conferência de supervisor; null desfaz.
  void useRemoteRelease(LocalUser? supervisor) => _remoteSupervisor = supervisor;

  /// O supervisor da operação: quem liberou à distância (uma vez só) ou o código e o PIN digitados.
  Future<LocalUser> _supervisor(String code, String pin) async {
    final remote = _remoteSupervisor;
    if (remote != null) {
      _remoteSupervisor = null;
      logger?.info('Liberação à distância usada', fields: {'supervisor_code': remote.code});
      return remote;
    }
    return auth.verify(code, pin);
  }

  /// Supervisor libera o que quem está no terminal não pode: código e PIN, a permissão e outra
  /// pessoa. Devolve quem liberou, ou null com o aviso.
  /// [allowSelf]: no autoatendimento quem abriu o turno pode liberar (quem pediu foi o cliente).
  Future<LocalUser?> authorize(String permission, String code, String pin, {bool allowSelf = false}) async {
    try {
      final supervisor = await _supervisor(code, pin);
      if (!supervisor.can(permission)) throw const PosException('FA757');
      if (!allowSelf && supervisor.id == actor?.id) throw const PosException('FA982');
      return supervisor;
    } on PosException catch (error) {
      _fail(error.code);
      return null;
    }
  }

  /// Descarta a venda (ou o orçamento) em andamento: itens, cliente, pagamentos e orçamento puxado;
  /// a reserva de cashback volta. Quem está no terminal sem a permissão da tela precisa do
  /// supervisor. Fica registrado para a central (sem dados do cliente). Devolve true quando descartou.
  Future<bool> discardCart({String supervisorCode = '', String supervisorPin = ''}) async {
    if (busy || cart.isEmpty) return false;
    final user = actor;
    LocalUser? supervisor;
    if (discardNeedsRelease) {
      supervisor = await authorize(discardPermission, supervisorCode, supervisorPin, allowSelf: screen == 'self_service');
      if (supervisor == null) return false;
    }
    final responsible = user ?? supervisor!;
    final items = cart.lines.length;
    final totalCents = cart.totalCents;
    database.enqueue('cart_discard', {
      'id': const Uuid().v7(),
      'screen': screen,
      'user_id': responsible.id,
      // Quem liberou, quando não é quem estava no terminal.
      'authorized_by': user == null || supervisor?.id == user.id ? null : supervisor?.id,
      'items_count': items,
      'total': totalCents / 100,
      'discarded_at': _clock().toUtc().toIso8601String(),
    }, now: _clock());
    pendingControlled = null;
    _payAfterControlled = false;
    _quoteAfterControlled = null;
    marginPending = false;
    pendingZeroStock = null;
    pendingWeight = null;
    _releaseCashback(cart.payments.where((payment) => payment.method == PaymentMethod.cashback));
    _undoPbm('Venda cancelada no caixa');
    saleCashback = null;
    _dropSaleCoupon();
    cart.clear();
    _applyFixedSeller();
    paying = false;
    results = const [];
    notice = null;
    info = quoteMode ? 'Tela limpa.' : 'Venda cancelada.';
    logger?.info('Venda descartada no PDV', fields: {
      'screen': screen,
      'items': items,
      if (supervisor != null) 'supervisor_code': supervisor.code,
    });
    onSaleSaved?.call();
    notifyListeners();
    return true;
  }

  /// Pode devolver o orçamento puxado para a lista (antes do pagamento)?
  bool get canReturnQuote => !quoteMode && cart.quoteId != null && !paying && !busy;

  /// Devolve o orçamento puxado para a lista do caixa: a tela fica limpa e o orçamento continua
  /// aberto na central, do jeito que estava (o que foi lido ou mudado aqui não vai para ele). Não é
  /// cancelamento de venda: não pede permissão.
  void returnQuote() {
    if (!canReturnQuote) return;
    final code = cart.quoteCode;
    pendingControlled = null;
    _payAfterControlled = false;
    _quoteAfterControlled = null;
    marginPending = false;
    pendingZeroStock = null;
    pendingWeight = null;
    _releaseCashback(cart.payments.where((payment) => payment.method == PaymentMethod.cashback));
    _undoPbm('Orçamento devolvido para a lista');
    saleCashback = null;
    _dropSaleCoupon();
    cart.clear();
    _applyFixedSeller();
    results = const [];
    notice = null;
    info = 'Orçamento $code devolvido para a lista.';
    logger?.info('Orçamento devolvido para a lista', fields: {'quote_code': code});
    onSaleSaved?.call();
    notifyListeners();
  }

  /// O que dizer ao operador depois do cancelamento. Sempre lembra de devolver o que foi pago.
  static String cancelMessage(String code, Map<String, dynamic> result) {
    const others = 'Cartão ou PIX: estorne na maquininha ou pelo banco.';
    if (result['already'] == true) {
      return 'A venda $code já estava cancelada na central. Confira se o cliente recebeu de volta o que pagou '
          '(dinheiro pela gaveta; cartão ou PIX, estorno na maquininha ou pelo banco).';
    }
    if (result['sale_kept'] != null) return 'NFC-e cancelada, mas a venda não foi desfeita: acerte pela devolução.';
    return switch (result['cash_refund'] as String?) {
      'same_session' => 'Venda $code cancelada. Devolva o dinheiro ao cliente pela gaveta. $others',
      'open_session' => 'Venda $code cancelada. A devolução do dinheiro foi registrada como sangria. $others',
      'no_session' => 'Venda $code cancelada. Devolva o dinheiro e registre a saída à mão. $others',
      _ => 'Venda $code cancelada. Devolva ao cliente o que foi pago. $others',
    };
  }

  /// A última venda foi cancelada neste caixa (o botão some).
  bool lastSaleCanceled = false;

  /// Prazo do cancelamento da NFC-e (o mesmo da central).
  static const cancelWindow = Duration(minutes: 30);

  /// Prazo do cancelamento da NF-e de venda (o mesmo da central).
  static const nfeCancelWindow = Duration(hours: 24);

  /// Nota autorizada da última venda (NFC-e ou NF-e), ainda no prazo de cancelar. Null quando não dá.
  LocalNfce? get cancelableNfce {
    final sale = lastSale;
    if (sale == null || sale.saleId == null || lastSaleCanceled) return null;
    return cancelableDocument(sale.saleId!);
  }

  /// Nota autorizada de uma venda deste caixa (NFC-e ou NF-e), ainda no prazo de cancelar. Null
  /// quando não dá: venda de outro caixa (a nota não está aqui), já cancelada, fora do prazo ou na tela
  /// do orçamento.
  LocalNfce? cancelableDocument(String saleId) {
    if (quoteMode || cancelNfce == null) return null;
    final document = database.nfceOfSale(saleId);
    final authorizedAt = document?.authorizedAt;
    if (document == null || document.status != 'authorized' || authorizedAt == null) return null;
    final window = document.isNfe ? nfeCancelWindow : cancelWindow;
    return _clock().difference(authorizedAt) < window ? document : null;
  }

  /// Por que a venda (da consulta de vendas) não pode ser cancelada aqui, para o botão apagado
  /// dizer ao operador. Null quando pode: venda deste caixa, nota autorizada e no prazo (30 minutos
  /// a NFC-e, 24 horas a NF-e) e alguém no caixa.
  String? cancelBlockReason(String saleId, {required bool mine}) {
    if (!mine) return 'Venda de outro caixa: cancele no caixa que fez a venda.';
    if (quoteMode || cancelNfce == null) return 'O cancelamento é feito no caixa.';
    final document = database.nfceOfSale(saleId);
    if (document == null) return 'A nota desta venda não está neste caixa.';
    if (document.status == 'canceled') return 'Esta venda já foi cancelada.';
    final authorizedAt = document.authorizedAt;
    if (document.status != 'authorized' || authorizedAt == null) return 'Só venda com a nota autorizada pode ser cancelada.';
    final window = document.isNfe ? nfeCancelWindow : cancelWindow;
    if (_clock().difference(authorizedAt) >= window) {
      return 'Passou o prazo de ${document.isNfe ? '24 horas' : '30 minutos'} para cancelar. Use a devolução.';
    }
    if (operator == null) return 'Entre no caixa para cancelar.';
    return null;
  }

  /// Cancela a última venda: o supervisor (outra pessoa, com "Cancelar NFC-e") libera no caixa e a
  /// central cancela a NFC-e na Sefaz e desfaz a venda. Antes, a fila sobe: a central precisa ter a
  /// venda e a nota. Devolve true quando a central confirmou.
  Future<bool> cancelLastSale({required String reason, required String supervisorCode, required String supervisorPin}) async {
    final sale = lastSale;
    if (sale == null || sale.saleId == null || lastSaleCanceled) return false;
    return cancelSale(saleId: sale.saleId!, saleCode: sale.code, reason: reason, supervisorCode: supervisorCode, supervisorPin: supervisorPin);
  }

  /// Cancela uma venda deste caixa (a última ou uma escolhida na consulta de vendas), com as mesmas
  /// regras: prazo da nota, supervisor com "Cancelar NFC-e" e a central cancelando na Sefaz.
  Future<bool> cancelSale({
    required String saleId,
    required String saleCode,
    required String reason,
    required String supervisorCode,
    required String supervisorPin,
  }) async {
    final current = operator;
    final document = cancelableDocument(saleId);
    final request = cancelNfce;
    if (current == null || document == null || request == null) return false;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final text = reason.trim();
      if (text.length < 15 || text.length > 255) throw const PosException('FA005');
      final supervisor = await _supervisor(supervisorCode, supervisorPin);
      if (!supervisor.can('fiscal.cancel')) throw const PosException('FA757');
      if (supervisor.id == current.id) throw const PosException('FA982');
      await syncNow?.call();
      if (database.outboxHasSale(saleId)) throw const PosException('FA756');
      final Map<String, dynamic> result;
      try {
        result = await request(document.id, text, supervisor.id);
      } on ApiException catch (error) {
        if (error.code == 'FA001') {
          // Sem resposta: a central pode ter cancelado ou nem ter recebido. Pedir de novo é seguro:
          // já cancelada, ela responde que está feito; na Sefaz, o pedido repetido é conferido pela chave.
          notice = ErrorDisplay.fromCode('FA001');
          info = 'Sem resposta da central. Tente de novo: se a venda já tiver sido cancelada, o caixa avisa.';
          return false;
        }
        throw PosException(error.code);
      }
      database.updateNfce(document.copyWith(status: 'canceled', reason: text), now: _clock());
      if (lastSale?.saleId == saleId) lastSaleCanceled = true;
      info = cancelMessage(saleCode, result);
      logger?.info('Venda cancelada no caixa', fields: {'sale_code': saleCode, 'supervisor_code': supervisor.code});
      onSaleSaved?.call();
      return true;
    } on PosException catch (error) {
      notice = ErrorDisplay.fromCode(error.code);
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> reprint() async {
    var sale = quoteMode ? lastQuote : lastSale;
    if (sale == null || busy) return;
    busy = true;
    notifyListeners();
    try {
      // Sem internet ao concluir, a central não disse se o cliente ganhou cupom: pergunta agora.
      if (!quoteMode && !lastSaleCanceled) {
        await _loadEarned(soldAt: _clock());
        sale = lastSale!;
      }
      // A reimpressão repete o comprovante (e o cashback); o cupom de conferência sai pela consulta de vendas.
      await _print(sale, checkCoupon: false, reprint: true);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Reimprime o comprovante da nota de uma venda da consulta (de qualquer caixa ou loja): montado da
  /// nota guardada aqui quando ela é deste caixa; senão, da nota guardada na central (o XML
  /// autorizado). Nota cancelada não reimprime (FA345). False quando não imprimiu (o aviso diz o porquê).
  Future<bool> reprintSale(String saleId, String saleCode) async {
    if (busy) return false;
    var document = database.nfceOfSale(saleId);
    if (document?.status == 'canceled') {
      _fail('FA345');
      return false;
    }
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final local = document != null && document.printable;
      if (!local) {
        final central = await _salePrint(saleId, 'reprint');
        if (central.code != null) {
          notice = ErrorDisplay.fromCode(central.code!);
          return false;
        }
        document = centralNfce(central.data!);
      }
      final lines = document.isNfe ? nfeReceiptLines(document) : buildNfceReprint(document, saleCode: saleCode);
      await _sendToPrinter(saleCode, lines, sale: SalePrintRef(saleId, 'receipt', reprint: true));
      logger?.info('Comprovante reimpresso pela consulta', fields: {'sale_code': saleCode, 'source': local ? 'local' : 'central'});
      return true;
    } on SharedPrintFallback catch (fallback) {
      logger?.warn('Servidor de impressão não imprimiu o comprovante', fields: {'error_code': fallback.code, 'sale_code': saleCode});
      notice = ErrorDisplay.fromCode(fallback.code);
      return true;
    } catch (error, stack) {
      logger?.error('Falha ao imprimir o comprovante', errorCode: _printErrorCode(error), error: error, stackTrace: stack, fields: {'sale_code': saleCode});
      notice = ErrorDisplay.fromCode(_printErrorCode(error));
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Cupom de conferência de uma venda finalizada (de qualquer caixa ou loja), com os dados da central:
  /// os códigos de barras do vendedor, do CPF/CNPJ na nota e dos produtos, para repor a venda numa
  /// venda nova. False quando não imprimiu (o aviso diz o porquê).
  Future<bool> printCheckCoupon(String saleId, String saleCode) async {
    if (busy) return false;
    busy = true;
    notice = null;
    notifyListeners();
    try {
      final result = await _salePrint(saleId, 'check-coupon');
      if (result.code != null) {
        notice = ErrorDisplay.fromCode(result.code!);
        return false;
      }
      final lines = buildSaleCheckCoupon(result.data!, deliveryFeeProductId: database.deliveryFeeProductId);
      await _sendToPrinter('$saleCode-conferencia', lines, sale: SalePrintRef(saleId, 'check', reprint: true));
      logger?.info('Cupom de conferência impresso', fields: {'sale_code': saleCode});
      return true;
    } on SharedPrintFallback catch (fallback) {
      logger?.warn('Servidor de impressão não imprimiu o cupom de conferência', fields: {'error_code': fallback.code, 'sale_code': saleCode});
      notice = ErrorDisplay.fromCode(fallback.code);
      return true;
    } catch (error, stack) {
      logger?.error('Falha ao imprimir o cupom de conferência', errorCode: _printErrorCode(error), error: error, stackTrace: stack, fields: {'sale_code': saleCode});
      notice = ErrorDisplay.fromCode(_printErrorCode(error));
      return false;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Imprime o QR Code do Pix em andamento (o mesmo da tela e do tablet), para o cliente ler no papel.
  /// Não lança o pagamento nem mexe na venda. False quando não imprimiu (o aviso diz o porquê).
  Future<bool> printPixQr(PixCharge charge) async {
    notice = null;
    try {
      final lines = buildPixQrCoupon(fiscal: database.fiscal, code: charge.code, cents: charge.cents, receiver: charge.receiver);
      await _sendToPrinter('pix-qr', lines);
      logger?.info('QR Code do Pix impresso');
      return true;
    } on SharedPrintFallback catch (fallback) {
      logger?.warn('Servidor de impressão não imprimiu o QR Code do Pix', fields: {'error_code': fallback.code});
      notice = ErrorDisplay.fromCode(fallback.code);
      return true;
    } catch (error, stack) {
      logger?.error('Falha ao imprimir o QR Code do Pix', errorCode: _printErrorCode(error), error: error, stackTrace: stack);
      notice = ErrorDisplay.fromCode(_printErrorCode(error));
      return false;
    } finally {
      notifyListeners();
    }
  }

  /// Como imprimir o cupom da venda em andamento, pelas formas de pagamento usadas: vale a opção
  /// mais forte (automática, depois perguntar, depois não imprimir). Pagamento sem forma cadastrada
  /// (o combinado na entrega, caixa antigo) imprime, como sempre.
  ReceiptPrintMode get _receiptPrintMode {
    var mode = ReceiptPrintMode.none;
    if (cart.payments.isEmpty) return ReceiptPrintMode.automatic;
    for (final payment in cart.payments) {
      var current = ReceiptPrintMode.automatic;
      for (final form in database.paymentForms) {
        if (form.id == payment.formId) current = form.receiptPrint;
      }
      if (current.index < mode.index) mode = current;
    }
    return mode;
  }

  /// Venda concluída à espera da resposta do operador: "Imprimir o cupom?".
  ({CompletedSale sale, LocalNfce? danfe})? _receiptAsk;

  /// A tela deve perguntar se imprime o cupom da venda que acabou de ser concluída.
  bool get asksReceiptPrint => _receiptAsk != null;

  /// Código da venda da pergunta, para o texto da janela.
  String? get receiptAskSaleCode => _receiptAsk?.sale.code;

  /// Resposta do operador à pergunta do cupom: imprime (com o que acompanha) ou segue sem imprimir.
  /// O cupom de conferência já saiu ao concluir a venda.
  /// A reimpressão continua disponível na última venda e na consulta de vendas.
  Future<void> answerReceiptPrint(bool print) async {
    final pending = _receiptAsk;
    if (pending == null) return;
    _receiptAsk = null;
    if (!print) {
      logger?.info('Cupom não impresso: o operador não quis', fields: {'sale_code': pending.sale.code});
      notifyListeners();
      return;
    }
    try {
      await _print(pending.sale, checkCoupon: false, earned: false);
      if (pending.danfe case final danfe?) await printDanfe(danfe);
    } finally {
      notifyListeners();
    }
  }

  /// A venda em andamento foi paga com uma forma que pede o cupom de conferência automático.
  /// Pagamento sem forma cadastrada (o combinado na entrega, caixa antigo) não conta.
  bool get _autoCheckCoupon {
    final ids = {for (final payment in cart.payments) ?payment.formId};
    return ids.isNotEmpty && database.paymentForms.any((form) => form.autoPrintCheckCoupon && ids.contains(form.id));
  }

  /// Os dados do cupom de conferência da venda que está sendo gravada, no formato que a central manda
  /// na consulta de vendas (app.pdv_sale_check_coupon): a venda ainda não subiu. A taxa de entrega
  /// fica fora (vem pela entrega).
  Map<String, dynamic> _checkCouponData({
    required String saleId,
    required String saleCode,
    required DateTime soldAt,
    LocalNfce? document,
  }) {
    final fiscal = database.fiscal;
    final seller = cart.seller;
    return {
      'sale_id': saleId,
      'sale_code': saleCode,
      'sold_at': soldAt.toUtc().toIso8601String(),
      'company': fiscal?['company'],
      'branch': fiscal?['branch'],
      'terminal': {'number': terminalNumber()},
      'document': document == null || !document.printable
          ? null
          : {'model': document.model, 'series': document.series, 'number': document.number, 'status': document.status},
      'seller': seller == null ? null : {'code': seller.code, 'name': seller.name},
      'invoice_document': cart.invoiceDocument,
      'items': [
        for (final (index, line) in cart.lines.indexed)
          if (!line.deliveryFee)
            {
              'line': index + 1,
              'product_id': line.product.id,
              'product_code': line.product.code,
              'product_name': line.product.name,
              'quantity': line.quantityMilli / 1000,
              'batch_number': line.product.controlledClass != null ? line.controlled?.batch?.number : line.batchNumber,
              'scan_code': database.checkCouponScanCode(
                productId: line.product.id,
                productCode: line.product.code,
                batchId: line.saleBatchId,
              ),
            },
      ],
    };
  }

  /// Busca na central o que imprimir da venda (reprint ou check-coupon). Devolve os dados ou o código do erro.
  Future<({Map<String, dynamic>? data, String? code})> _salePrint(String saleId, String print) async {
    final fetch = fetchSalePrint;
    final user = actor;
    if (fetch == null) return (data: null, code: 'FA984');
    if (user == null || !user.can('pdv.sales_search')) return (data: null, code: 'FA002');
    try {
      return (data: await fetch(user.id, saleId, print), code: null);
    } on ApiException catch (error) {
      return (data: null, code: _onlineCode(error.code));
    }
  }

  /// A consulta de vendas aparece para quem está no caixa com a permissão (e com a central ligada).
  bool get canSearchSales => searchSales != null && can('pdv.sales_search');

  /// Formas de pagamento do caixa: as cadastradas na retaguarda (só as de tipo conhecido), na ordem
  /// de uso de quem está no caixa nos últimos 30 dias (calculada na central); as que a pessoa não usou
  /// vêm depois, na ordem da retaguarda. Vazia, o pagamento mostra os tipos de sempre.
  List<LocalPaymentForm> get paymentForms {
    final forms = [
      for (final form in database.paymentForms)
        if (PaymentMethod.values.any((method) => method.code == form.kind)) form,
    ];
    final order = operator?.paymentOrder ?? const <String>[];
    if (order.isEmpty) return forms;
    int rank(LocalPaymentForm form) {
      final index = order.indexOf(form.id);
      return index < 0 ? order.length : index;
    }
    // Ordenação estável: entre as não usadas, fica a ordem da retaguarda.
    final indexed = [for (var i = 0; i < forms.length; i += 1) (i, forms[i])];
    indexed.sort((x, y) => rank(x.$2) != rank(y.$2) ? rank(x.$2).compareTo(rank(y.$2)) : x.$1.compareTo(y.$1));
    return [for (final (_, form) in indexed) form];
  }

  /// A pessoa no caixa tem ordem de uso das formas de pagamento (a mais usada já vem marcada).
  bool get hasPaymentHabit => operator?.paymentOrder.isNotEmpty ?? false;

  /// Separação dos pedidos: só com a permissão e a ligação com a central.
  bool get canSeparate => separationCall != null && can('pdv.separation');

  /// Pedidos esperando separação na filial (ninguém pegou ainda); nulo enquanto não consultou.
  int? separationPending;

  /// Aviso sonoro de pedido novo na separação. Os testes trocam por um contador.
  void Function() separationAlert = () {};

  /// Consulta quantos pedidos esperam separação. Quando o número sobe (ou já há pedidos na primeira
  /// consulta), toca o aviso. Sem permissão, sem internet ou sem resposta, não muda nada.
  Future<void> refreshSeparationPending() async {
    if (!canSeparate) {
      if (separationPending != null) {
        separationPending = null;
        notifyListeners();
      }
      return;
    }
    final result = await separationRequest(
      (user) => '?${Uri(queryParameters: {'userId': user, 'statuses': 'pending'}).query}',
    );
    if (result.code != null) return;
    final count = ((result.data as List?) ?? const []).length;
    final previous = separationPending;
    if (count == previous) return;
    separationPending = count;
    if (count > (previous ?? 0)) {
      logger?.info('Pedido novo na separação', fields: {'pending': count});
      separationAlert();
    }
    notifyListeners();
  }

  /// Chamada da separação com quem está no terminal ([path] recebe o id dele; o corpo leva userId).
  /// Devolve a resposta ou o código do erro (sem internet: FA984).
  Future<({Object? data, String? code})> separationRequest(String Function(String userId) path, [Map<String, Object?>? body]) async {
    final call = separationCall;
    final user = actor;
    if (call == null) return (data: null, code: 'FA984');
    if (user == null || !user.can('pdv.separation')) return (data: null, code: 'FA002');
    try {
      return (data: await call(path(user.id), body == null ? null : {...body, 'userId': user.id}), code: null);
    } on ApiException catch (error) {
      return (data: null, code: _onlineCode(error.code));
    }
  }

  /// Quem libera a separação sem conferir tudo: código e PIN de quem tem a permissão (pode ser quem separa).
  Future<LocalUser?> authorizeCheckoutRelease(String code, String pin) => authorize('pdv.checkout_release', code, pin, allowSelf: true);

  static String _onlineCode(String code) => const {'FA001', 'FA008', 'FA009'}.contains(code) ? 'FA984' : code;

  /// Busca a consulta de vendas na central. Devolve os dados ou o código do erro.
  Future<({Map<String, dynamic>? data, String? code})> loadSaleSearch(Map<String, String> filter) async {
    final fetch = searchSales;
    final user = actor;
    if (fetch == null) return (data: null, code: 'FA984');
    if (user == null || !user.can('pdv.sales_search')) return (data: null, code: 'FA002');
    try {
      return (data: await fetch(user.id, filter), code: null);
    } on ApiException catch (error) {
      return (data: null, code: _onlineCode(error.code));
    }
  }

  /// Detalhe da venda ou do orçamento escolhido na consulta.
  Future<({Map<String, dynamic>? data, String? code})> loadSaleDetail(String kind, String id) async {
    final fetch = fetchSaleDetail;
    final user = actor;
    if (fetch == null) return (data: null, code: 'FA984');
    if (user == null || !user.can('pdv.sales_search')) return (data: null, code: 'FA002');
    try {
      return (data: await fetch(user.id, kind, id), code: null);
    } on ApiException catch (error) {
      return (data: null, code: _onlineCode(error.code));
    }
  }

  /// DANFE A4 da NF-e autorizada: guarda o PDF e manda à impressora padrão pelo programa de PDF do
  /// Windows; se não der, abre o PDF para imprimir à mão. Falha não desfaz a venda.
  Future<void> printDanfe(LocalNfce nfe) async {
    final printer = danfePrinter;
    if (printer == null) return;
    try {
      final printed = await printer.print(nfe.accessKey, await buildDanfeA4(nfe.xml));
      lastDanfePath = printed.file.path;
      if (printed.result == DanfeResult.printedHere) {
        logger?.warn('Servidor de impressão não imprimiu o DANFE', fields: {'error_code': 'FA335', 'number': nfe.number});
        notice = ErrorDisplay.fromCode('FA335');
      } else if (printed.result != DanfeResult.printed) {
        notice = ErrorDisplay.fromCode('FA783');
      }
    } catch (error, stack) {
      logger?.error('Falha ao gerar ou imprimir o DANFE', errorCode: 'FA783', error: error, stackTrace: stack, fields: {'number': nfe.number});
      notice = ErrorDisplay.fromCode('FA783');
    }
  }

  /// Imprime o comprovante com o cashback ([receipt]) e o cupom de conferência ([checkCoupon]). Cada
  /// um sai por si: a falha de um não impede os outros.
  Future<void> _print(CompletedSale sale, {bool receipt = true, bool checkCoupon = true, bool earned = true, bool reprint = false}) async {
    final id = sale.saleId;
    SalePrintRef? ref(String piece) => id == null ? null : SalePrintRef(id, piece, reprint: reprint);
    if (receipt) {
      await _printPiece(sale, sale.code, sale.lines, ref('receipt'));
      if (sale.cashbackLines case final cashback?) await _printPiece(sale, '${sale.code}-cashback', cashback, ref('cashback'));
    }
    // O cupom ganho sai sempre, mesmo quando o comprovante não é impresso: o cliente precisa do papel.
    if (earned && !(reprint && lastSaleCanceled)) {
      for (final (index, lines) in sale.earnedCoupons.indexed) {
        await _printPiece(sale, '${sale.code}-cupom${index + 1}', lines, ref('coupon'));
      }
    }
    if (sale.checkCouponLines case final check? when checkCoupon) await _printPiece(sale, '${sale.code}-conferencia', check, ref('check'));
  }

  Future<void> _printPiece(CompletedSale sale, String name, List<ReceiptLine> lines, SalePrintRef? ref) async {
    try {
      await _sendToPrinter(name, lines, sale: ref);
    } on SharedPrintFallback catch (fallback) {
      // Servidor de impressão da loja fora: o comprovante ficou em PDF.
      logger?.warn('Servidor de impressão não imprimiu o comprovante', fields: {'error_code': fallback.code, 'sale_code': sale.code, 'err': '${fallback.cause}'});
      notice = ErrorDisplay.fromCode(fallback.code);
    } catch (error, stack) {
      logger?.error('Falha ao imprimir o comprovante', errorCode: _printErrorCode(error), error: error, stackTrace: stack, fields: {'sale_code': sale.code});
      notice = ErrorDisplay.fromCode(_printErrorCode(error));
    }
  }
}
