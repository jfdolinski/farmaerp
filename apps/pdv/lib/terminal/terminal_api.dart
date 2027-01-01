import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;

import 'package:http/http.dart' as http;
import 'package:print_share/print_share.dart' show PrintServerIdentity;

import '../core/local_logger.dart';
import '../core/trace_id.dart';
import '../local/local_database.dart';

/// Erro da API, já com código do catálogo. Sem conexão, o código é FA001.
class ApiException implements Exception {
  const ApiException(this.code, {this.traceId});

  final String code;
  final String? traceId;

  @override
  String toString() => 'ApiException($code, $traceId)';
}

class PairingRequest {
  const PairingRequest({required this.requestId, required this.code});

  final String requestId;
  final String code;
}

class PairingStatus {
  const PairingStatus({
    required this.status,
    this.terminalId,
    this.terminalStatus,
  });

  final String status;
  final String? terminalId;
  final String? terminalStatus;
}

class AccessToken {
  const AccessToken({required this.value, required this.expiresAt});

  final String value;
  final DateTime expiresAt;
}

abstract class TerminalApi {
  Future<PairingRequest> createPairing({
    required String publicKey,
    required String signature,
    required String platform,
    required String deviceName,
    required String appVersion,
    required String keyStorage,
  });

  Future<PairingStatus> pairingStatus({
    required String requestId,
    required String publicKey,
  });

  Future<String> challenge(String terminalId);

  Future<AccessToken> token({
    required String challenge,
    required String signature,
  });

  /// Retorna o número do terminal, usado no código das vendas.
  Future<int?> heartbeat({
    required String accessToken,
    required String appVersion,
    DateTime? lastSyncAt,
    int? outboxPending,
  });

  /// Apresenta à central o Suri Impressão pareado (só o resumo da chave dele).
  Future<void> introducePrintServer({required String accessToken, required PrintServerIdentity identity});

  /// Sobe um pacote da outbox, em ordem.
  Future<List<PushResult>> push({
    required String accessToken,
    required List<OutboxItem> items,
  });

  /// Busca de cliente com internet: lista com o documento mascarado.
  Future<List<CustomerSummary>> searchCustomers({
    required String accessToken,
    required String query,
  });

  /// Cliente escolhido, inteiro. A partir daqui a descida o mantém atualizado.
  Future<PullItem> customer({
    required String accessToken,
    required String id,
  });

  /// Histórico de compras do cliente na rede (com internet).
  Future<Map<String, dynamic>> customerHistory({required String accessToken, required String id});

  /// Cadastro do cliente na tela de vendas (com internet). Devolve o cliente como na escolha.
  Future<PullItem> createCustomer({required String accessToken, required Map<String, Object?> data});

  /// Dados públicos do CNPJ, para preencher o cadastro de pessoa jurídica (com internet).
  Future<Map<String, dynamic>> lookupCnpj({required String accessToken, required String operatorId, required String cnpj});

  /// Correção do cadastro do cliente (com internet): devolve o cliente atualizado, como na escolha,
  /// e os consentimentos como ficaram.
  Future<({PullItem customer, Map<String, bool> consents})> updateCustomer({
    required String accessToken,
    required String customerId,
    required Map<String, Object?> data,
  });

  /// Consentimentos atuais do cliente (com internet), para a tela de correção do cadastro.
  Future<Map<String, bool>> customerConsents({required String accessToken, required String customerId, required String operatorId});

  /// Endereço ou telefone do cliente (com internet): inclui (sem [contactId]) ou altera. Devolve o
  /// cliente atualizado, como na escolha.
  Future<PullItem> saveCustomerContact({
    required String accessToken,
    required String customerId,
    required String operatorId,
    required String kind,
    String? contactId,
    required Map<String, Object?> data,
  });

  /// Crediário do cliente pelo caixa (com internet): [kind] due_date, renegotiate ou debit. A central
  /// confere a permissão de [operatorId] na filial do terminal. Devolve o cliente atualizado.
  Future<PullItem> creditAction({
    required String accessToken,
    required String customerId,
    required String operatorId,
    required String kind,
    required Map<String, Object?> data,
  });

  /// Taxa de entrega calculada pelo Flow (com internet): o valor da venda, à vista ('cash') ou a prazo
  /// ('term'), a forma da entrega e o endereço. Devolve {fee: "7.50"}; FA684 quando o Flow não calcula.
  Future<Map<String, dynamic>> deliveryFee({required String accessToken, required Map<String, Object?> data});

  /// Entregas da loja (com internet): as que esperam a baixa e as do dia, e os pedidos do Flow vendidos.
  Future<Map<String, dynamic>> deliveries({required String accessToken});

  /// Endereço da retaguarda (WEB_URL da central), que o botão Retaguarda abre no navegador. FA262
  /// quando a central não tem o endereço.
  Future<String> webUrl({required String accessToken});

  /// Anotações de compra e encomendas pendentes da loja (com internet), para quem lança no caixa.
  Future<Map<String, dynamic>> purchaseRequests({required String accessToken, required String userId});

  /// Encomenda entregue ao cliente (FA259 quando a situação já não permite).
  Future<Map<String, dynamic>> deliverPurchaseRequest({required String accessToken, required String requestId, required String userId});

  /// Inicia a baixa: prende a entrega ao turno deste terminal (FA685 quando está com outro caixa).
  Future<Map<String, dynamic>> claimDelivery({required String accessToken, required String deliveryId, required String cashSessionId});

  /// Corrigir endereço da entrega parada no Flow (endereço não achado no mapa).
  Future<Map<String, dynamic>> correctDeliveryAddress({
    required String accessToken,
    required String deliveryId,
    required String userId,
    required String address,
    String? reference,
  });

  /// Endereço do CEP pela central (base da rede ou ViaCEP). FA680 quando não existe.
  Future<Map<String, dynamic>> postalCode({required String accessToken, required String postalCode});

  /// Ruas da cidade pelo nome, pela central.
  Future<List<Map<String, dynamic>>> searchStreets({
    required String accessToken,
    required String state,
    required String city,
    required String cityCode,
    required String query,
  });

  /// CEPs da cidade da loja que mudaram depois de ([afterAt], [afterId]), em partes.
  Future<List<Map<String, dynamic>>> cityPostalCodes({required String accessToken, String? afterAt, String? afterId});

  /// Últimas 10 vendas do produto na filial do terminal (com internet), para a janela do desconto.
  Future<List<Map<String, dynamic>>> productSales({required String accessToken, required String operatorId, required String productId});

  /// Estoque do produto em cada filial do grupo (com internet).
  Future<List<Map<String, dynamic>>> networkStock({
    required String accessToken,
    required String productId,
  });

  /// Venda da loja para devolver, pelo código do comprovante (com internet).
  Future<Map<String, dynamic>> saleForReturn({required String accessToken, required String code});

  /// Documento de devolução em dinheiro, para a sangria (com internet).
  Future<Map<String, dynamic>> returnDocument({required String accessToken, required String code});

  /// Crédito de devolução com saldo, para pagar uma compra (com internet).
  Future<Map<String, dynamic>> returnCredit({required String accessToken, required String code});

  /// Cashback do cliente: saldo, consentimento e parâmetros (com internet).
  Future<Map<String, dynamic>> cashback({required String accessToken, required String customerId});

  /// Preços da concorrência do produto, vindos do Catálogo (com internet). [operatorId] precisa da permissão.
  Future<Map<String, dynamic>> competitorPrices({required String accessToken, required String operatorId, required String productId});

  /// PIN do cliente (tela do cliente): grava o que ele escolheu no tablet. [operatorId] responde por isso.
  Future<void> saveCustomerPin({required String accessToken, required String customerId, required String operatorId, required String pin});

  /// Saldos do cliente, depois do PIN conferido na central.
  Future<Map<String, dynamic>> customerBalances({required String accessToken, required String customerId, required String pin});

  /// Reserva o uso do cashback (a venda confirma). Devolve o id da reserva e o saldo que sobra.
  Future<Map<String, dynamic>> cashbackReserve({
    required String accessToken,
    required String customerId,
    required double amount,
    required double saleTotal,
  });

  /// Libera a reserva quando a venda não acontece.
  Future<void> cashbackRelease({required String accessToken, required String reservationId});

  /// Reserva o cupom de desconto para a venda em andamento (a venda confirma) e devolve as condições.
  Future<Map<String, dynamic>> couponReserve({required String accessToken, required String code, String? customerId});

  /// Libera a reserva do cupom quando a venda não acontece.
  Future<void> couponRelease({required String accessToken, required String reservationId});

  /// Desconto DVA: concorrentes da loja, saldo do mês e quanto ainda cabe na venda.
  Future<Map<String, dynamic>> dvaOptions({required String accessToken, required String userId, required String saleRef});

  /// Reserva a verba do DVA (a venda confirma).
  Future<Map<String, dynamic>> dvaReserve({required String accessToken, required Map<String, Object?> data});

  /// Devolve a verba dos DVA que saíram da venda.
  Future<void> dvaRelease({required String accessToken, required List<String> reservationIds});

  /// Cupons que o cliente ganhou com a venda. Perguntar de novo devolve os mesmos.
  Future<List<Map<String, dynamic>>> couponAward({
    required String accessToken,
    required String saleId,
    required String customerId,
    required List<Map<String, Object?>> items,
  });

  /// Orçamentos abertos e válidos da loja (com internet).
  Future<List<Map<String, dynamic>>> openQuotes({required String accessToken});

  /// Consulta de vendas: vendas e orçamentos da filial no período, com os filtros (com internet).
  /// [userId] é quem está no caixa; a central confere a permissão.
  Future<Map<String, dynamic>> saleSearch({required String accessToken, required String userId, required Map<String, String> filter});

  /// Detalhe da venda ou do orçamento da consulta ([kind]: sale ou quote).
  Future<Map<String, dynamic>> saleSearchDetail({required String accessToken, required String userId, required String kind, required String id});

  /// Impressão de uma venda da consulta: [print] reprint (a nota guardada na central, para a 2ª via)
  /// ou check-coupon (os dados do cupom de conferência).
  Future<Map<String, dynamic>> saleSearchPrint({required String accessToken, required String userId, required String saleId, required String print});

  /// Separação dos pedidos de canais (com internet): [path] depois de /terminals/separation (lista
  /// com a busca, ou /{pedido} e a ação); com [body], POST.
  Future<Object?> separation({required String accessToken, required String path, Map<String, Object?>? body});

  /// Liberação à distância (com internet): [path] depois de /terminals/release-requests (vazio para
  /// pedir, /{pedido} para consultar, /{pedido}/consume e /{pedido}/cancel); com [body], POST.
  Future<Object?> releaseRequest({required String accessToken, required String path, Map<String, Object?>? body});

  /// PBM: programas de benefício ligados na loja (com internet).
  Future<List<Map<String, dynamic>>> pbmPrograms({required String accessToken});

  /// PIN vencido trocado no caixa: a central confere o atual e a regra e devolve o hash e a data novos.
  Future<({String pinHash, DateTime pinSetAt})> changeUserPin({
    required String accessToken,
    required String userId,
    required String currentPin,
    required String newPin,
  });

  /// PBM: consulta o programa e registra a autorização dos itens aceitos (com o preço de cada um).
  Future<Map<String, dynamic>> pbmAuthorize({
    required String accessToken,
    required String programId,
    required String beneficiary,
    required List<Map<String, Object?>> items,
  });

  /// PBM: confirma a autorização com a venda (depois do pagamento).
  Future<void> pbmConfirm({required String accessToken, required String authorizationId, required String saleId});

  /// PBM: desfaz a autorização da venda que não aconteceu.
  Future<void> pbmUndo({required String accessToken, required String authorizationId, required String reason});

  /// Orçamento pela plaquinha ou pelo código do cupom (com internet).
  Future<Map<String, dynamic>> quote({required String accessToken, required String key});

  /// Registra a chave de criptografia do caixa (NFC-e), assinada pela chave do terminal.
  Future<void> registerFiscalKey({required String accessToken, required String publicKey, required String signature});

  /// Certificado e CSC da NFC-e, cifrados para a chave do caixa.
  Future<Map<String, dynamic>> nfceCredentials({required String accessToken});

  /// Pede à central o cancelamento da NFC-e (e da venda), liberado por um supervisor (com internet).
  Future<Map<String, dynamic>> cancelNfce({
    required String accessToken,
    required String documentId,
    required String reason,
    required String supervisorId,
  });

  /// Um pacote da descida. Sem cursor, a carga inteira.
  Future<PullPage> pull({
    required String accessToken,
    String? cursor,
    String? until,
    String? after,
  });
}

class HttpTerminalApi implements TerminalApi {
  HttpTerminalApi({
    required this.baseUrl,
    http.Client? client,
    this.logger,
    this.timeout = const Duration(seconds: 10),
    this.pullTimeout = const Duration(seconds: 60),
    this.onServerTime,
  }) : _client = client ?? http.Client();

  final String baseUrl;
  final LocalLogger? logger;
  final Duration timeout;

  /// O pacote da descida é maior e pode levar mais tempo em rede lenta.
  final Duration pullTimeout;

  /// Hora do servidor em cada resposta (cabeçalho Date), com o tempo que ela demorou: acerta a hora do PDV.
  final void Function(DateTime server, Duration roundTrip)? onServerTime;
  final http.Client _client;

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, Object?> body, {
    String? accessToken,
    Duration? requestTimeout,
  }) async {
    final json = await _request(
      path,
      body: body,
      accessToken: accessToken,
      requestTimeout: requestTimeout,
    );
    if (json is Map<String, dynamic>) return json;
    throw const ApiException('FA000');
  }

  /// POST com corpo, ou GET sem corpo. Devolve o JSON da resposta, objeto ou lista.
  Future<Object?> _request(
    String path, {
    Map<String, Object?>? body,
    String? accessToken,
    Duration? requestTimeout,
  }) async {
    final traceId = newTraceId();
    final headers = {
      'Content-Type': 'application/json',
      'X-Trace-Id': traceId,
      'Authorization': ?(accessToken == null ? null : 'Bearer $accessToken'),
    };
    final uri = Uri.parse('$baseUrl$path');
    http.Response response;
    final watch = Stopwatch()..start();
    try {
      response = await (body == null
              ? _client.get(uri, headers: headers)
              : _client.post(uri, headers: headers, body: jsonEncode(body)))
          .timeout(requestTimeout ?? timeout);
    } catch (error) {
      logger?.warn(
        'Falha de conexão com a API',
        traceId: traceId,
        fields: {'route': path, 'err': error.toString()},
      );
      throw ApiException('FA001', traceId: traceId);
    }

    _tellTime(response.headers['date'], watch.elapsed);

    Object? json;
    try {
      json = jsonDecode(response.body);
    } catch (_) {
      json = null;
    }

    if (response.statusCode >= 200 && response.statusCode < 300 && json != null) {
      return json;
    }
    final code = (json is Map ? json['code'] as String? : null) ?? 'FA000';
    logger?.warn(
      'A API recusou a operação',
      traceId: traceId,
      fields: {'route': path, 'status': response.statusCode, 'error_code': code},
    );
    throw ApiException(code, traceId: traceId);
  }

  /// Cabeçalho ausente ou ilegível não atrapalha a resposta.
  void _tellTime(String? date, Duration roundTrip) {
    if (date == null) return;
    try {
      onServerTime?.call(HttpDate.parse(date), roundTrip);
    } catch (_) {
      // Sem a hora nesta resposta: fica para a próxima.
    }
  }

  @override
  Future<PairingRequest> createPairing({
    required String publicKey,
    required String signature,
    required String platform,
    required String deviceName,
    required String appVersion,
    required String keyStorage,
  }) async {
    final json = await _post('/terminals/pairing/requests', {
      'publicKey': publicKey,
      'signature': signature,
      'platform': platform,
      'deviceName': deviceName,
      'appVersion': appVersion,
      'keyStorage': keyStorage,
    });
    return PairingRequest(
      requestId: json['requestId'] as String,
      code: json['code'] as String,
    );
  }

  @override
  Future<PairingStatus> pairingStatus({
    required String requestId,
    required String publicKey,
  }) async {
    final json = await _post('/terminals/pairing/status', {
      'requestId': requestId,
      'publicKey': publicKey,
    });
    return PairingStatus(
      status: json['status'] as String,
      terminalId: json['terminalId'] as String?,
      terminalStatus: json['terminalStatus'] as String?,
    );
  }

  @override
  Future<String> challenge(String terminalId) async {
    final json = await _post('/terminals/auth/challenge', {
      'terminalId': terminalId,
    });
    return json['challenge'] as String;
  }

  @override
  Future<AccessToken> token({
    required String challenge,
    required String signature,
  }) async {
    final json = await _post('/terminals/auth/token', {
      'challenge': challenge,
      'signature': signature,
    });
    return AccessToken(
      value: json['accessToken'] as String,
      expiresAt: DateTime.parse(json['expiresAt'] as String),
    );
  }

  @override
  Future<int?> heartbeat({
    required String accessToken,
    required String appVersion,
    DateTime? lastSyncAt,
    int? outboxPending,
  }) async {
    final json = await _post('/terminals/heartbeat', {
      'appVersion': appVersion,
      'lastSyncAt': ?lastSyncAt?.toUtc().toIso8601String(),
      'outboxPending': ?outboxPending,
    }, accessToken: accessToken);
    return json['terminalNumber'] as int?;
  }

  @override
  Future<void> introducePrintServer({required String accessToken, required PrintServerIdentity identity}) async {
    await _post('/terminals/print-server', {
      'id': identity.id,
      'tokenHash': identity.tokenHash,
      'name': identity.name,
      'appVersion': identity.version,
    }, accessToken: accessToken);
  }

  @override
  Future<List<PushResult>> push({
    required String accessToken,
    required List<OutboxItem> items,
  }) async {
    final json = await _post(
      '/terminals/sync/push',
      {'items': [for (final item in items) item.toJson()]},
      accessToken: accessToken,
      requestTimeout: pullTimeout,
    );
    return (json['results'] as List)
        .cast<Map<String, dynamic>>()
        .map(PushResult.fromJson)
        .toList();
  }

  @override
  Future<List<CustomerSummary>> searchCustomers({
    required String accessToken,
    required String query,
  }) async {
    // POST: o CPF da busca não vai na URL.
    final json = await _request(
      '/terminals/customers/search',
      body: {'query': query},
      accessToken: accessToken,
    );
    if (json is! List) throw const ApiException('FA000');
    return json.cast<Map<String, dynamic>>().map(CustomerSummary.fromJson).toList();
  }

  @override
  Future<PullItem> customer({
    required String accessToken,
    required String id,
  }) async {
    final json = await _request(
      '/terminals/customers/${Uri.encodeComponent(id)}',
      accessToken: accessToken,
    );
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return PullItem(
      type: 'customer',
      id: json['id'] as String,
      data: json['data'] as Map<String, dynamic>?,
    );
  }

  @override
  Future<List<Map<String, dynamic>>> productSales({required String accessToken, required String operatorId, required String productId}) async {
    final json = await _request(
      '/terminals/product-sales/${Uri.encodeComponent(productId)}?userId=${Uri.encodeQueryComponent(operatorId)}',
      accessToken: accessToken,
    );
    if (json is! List) throw const ApiException('FA000');
    return json.cast<Map<String, dynamic>>();
  }

  @override
  Future<List<Map<String, dynamic>>> networkStock({
    required String accessToken,
    required String productId,
  }) async {
    final json = await _request('/terminals/stock/${Uri.encodeComponent(productId)}', accessToken: accessToken);
    if (json is! List) throw const ApiException('FA000');
    return json.cast<Map<String, dynamic>>();
  }

  @override
  Future<Map<String, dynamic>> saleForReturn({required String accessToken, required String code}) async {
    final json = await _request('/terminals/sales/${Uri.encodeComponent(code)}', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Map<String, dynamic>> returnDocument({required String accessToken, required String code}) async {
    final json = await _request('/terminals/returns/${Uri.encodeComponent(code)}', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Map<String, dynamic>> returnCredit({required String accessToken, required String code}) async {
    final json = await _request('/terminals/return-credits/${Uri.encodeComponent(code)}', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Map<String, dynamic>> cashback({required String accessToken, required String customerId}) async {
    final json = await _request('/terminals/cashback/${Uri.encodeComponent(customerId)}', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Map<String, dynamic>> competitorPrices({required String accessToken, required String operatorId, required String productId}) async {
    final json = await _request(
      '/terminals/competitor-prices',
      accessToken: accessToken,
      body: {'operatorId': operatorId, 'productId': productId},
    );
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<void> saveCustomerPin({required String accessToken, required String customerId, required String operatorId, required String pin}) async {
    await _request(
      '/terminals/customers/${Uri.encodeComponent(customerId)}/pin',
      accessToken: accessToken,
      body: {'operatorId': operatorId, 'pin': pin},
    );
  }

  @override
  Future<Map<String, dynamic>> customerBalances({required String accessToken, required String customerId, required String pin}) async {
    final json = await _request('/terminals/customers/${Uri.encodeComponent(customerId)}/balances', accessToken: accessToken, body: {'pin': pin});
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Map<String, dynamic>> cashbackReserve({
    required String accessToken,
    required String customerId,
    required double amount,
    required double saleTotal,
  }) async {
    final json = await _request(
      '/terminals/cashback/reserve',
      accessToken: accessToken,
      body: {'customerId': customerId, 'amount': amount, 'saleTotal': saleTotal},
    );
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<void> cashbackRelease({required String accessToken, required String reservationId}) async {
    await _request('/terminals/cashback/release', accessToken: accessToken, body: {'reservationId': reservationId});
  }

  @override
  Future<Map<String, dynamic>> couponReserve({required String accessToken, required String code, String? customerId}) async {
    final json = await _request('/terminals/coupons/reserve', accessToken: accessToken, body: {'code': code, 'customerId': customerId});
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<void> couponRelease({required String accessToken, required String reservationId}) async {
    await _request('/terminals/coupons/release', accessToken: accessToken, body: {'reservationId': reservationId});
  }

  @override
  Future<Map<String, dynamic>> dvaOptions({required String accessToken, required String userId, required String saleRef}) async {
    final json = await _request('/terminals/dva/options', accessToken: accessToken, body: {'userId': userId, 'saleRef': saleRef});
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Map<String, dynamic>> dvaReserve({required String accessToken, required Map<String, Object?> data}) async {
    final json = await _request('/terminals/dva/reserve', accessToken: accessToken, body: data);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<void> dvaRelease({required String accessToken, required List<String> reservationIds}) async {
    await _request('/terminals/dva/release', accessToken: accessToken, body: {'reservationIds': reservationIds});
  }

  @override
  Future<List<Map<String, dynamic>>> couponAward({
    required String accessToken,
    required String saleId,
    required String customerId,
    required List<Map<String, Object?>> items,
  }) async {
    final json = await _request(
      '/terminals/coupons/award',
      accessToken: accessToken,
      body: {'saleId': saleId, 'customerId': customerId, 'items': items},
    );
    if (json is! Map<String, dynamic> || json['coupons'] is! List) throw const ApiException('FA000');
    return (json['coupons'] as List).cast<Map<String, dynamic>>();
  }

  @override
  Future<({String pinHash, DateTime pinSetAt})> changeUserPin({
    required String accessToken,
    required String userId,
    required String currentPin,
    required String newPin,
  }) async {
    final json = await _post('/terminals/users/$userId/pin', {'currentPin': currentPin, 'newPin': newPin}, accessToken: accessToken);
    final hash = json['pinHash'];
    final at = json['pinSetAt'] is String ? DateTime.tryParse(json['pinSetAt'] as String) : null;
    if (hash is! String || at == null) throw const ApiException('FA000');
    return (pinHash: hash, pinSetAt: at);
  }

  @override
  Future<List<Map<String, dynamic>>> pbmPrograms({required String accessToken}) async {
    final json = await _request('/terminals/pbm/programs', accessToken: accessToken);
    if (json is! List) throw const ApiException('FA000');
    return json.cast<Map<String, dynamic>>();
  }

  @override
  Future<Map<String, dynamic>> pbmAuthorize({
    required String accessToken,
    required String programId,
    required String beneficiary,
    required List<Map<String, Object?>> items,
  }) async {
    final json = await _request(
      '/terminals/pbm/authorize',
      accessToken: accessToken,
      body: {'programId': programId, 'beneficiary': beneficiary, 'items': items},
    );
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<void> pbmConfirm({required String accessToken, required String authorizationId, required String saleId}) async {
    await _request('/terminals/pbm/${Uri.encodeComponent(authorizationId)}/confirm', accessToken: accessToken, body: {'saleId': saleId});
  }

  @override
  Future<void> pbmUndo({required String accessToken, required String authorizationId, required String reason}) async {
    await _request('/terminals/pbm/${Uri.encodeComponent(authorizationId)}/undo', accessToken: accessToken, body: {'reason': reason});
  }

  @override
  Future<Map<String, dynamic>> saleSearch({required String accessToken, required String userId, required Map<String, String> filter}) async {
    final params = Uri(queryParameters: {'userId': userId, ...filter}).query;
    final json = await _request('/terminals/sale-search?$params', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Map<String, dynamic>> saleSearchDetail({required String accessToken, required String userId, required String kind, required String id}) async {
    final params = Uri(queryParameters: {'userId': userId}).query;
    final json = await _request(
      '/terminals/sale-search/${Uri.encodeComponent(kind)}/${Uri.encodeComponent(id)}?$params',
      accessToken: accessToken,
    );
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Map<String, dynamic>> saleSearchPrint({required String accessToken, required String userId, required String saleId, required String print}) async {
    final params = Uri(queryParameters: {'userId': userId}).query;
    final json = await _request(
      '/terminals/sale-search/sale/${Uri.encodeComponent(saleId)}/${Uri.encodeComponent(print)}?$params',
      accessToken: accessToken,
    );
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Object?> separation({required String accessToken, required String path, Map<String, Object?>? body}) =>
      _request('/terminals/separation$path', body: body, accessToken: accessToken);

  @override
  Future<Object?> releaseRequest({required String accessToken, required String path, Map<String, Object?>? body}) =>
      _request('/terminals/release-requests$path', body: body, accessToken: accessToken);

  @override
  Future<List<Map<String, dynamic>>> openQuotes({required String accessToken}) async {
    final json = await _request('/terminals/quotes', accessToken: accessToken);
    if (json is! List) throw const ApiException('FA000');
    return json.cast<Map<String, dynamic>>();
  }

  @override
  Future<Map<String, dynamic>> quote({required String accessToken, required String key}) async {
    final json = await _request('/terminals/quotes/${Uri.encodeComponent(key)}', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<PullPage> pull({
    required String accessToken,
    String? cursor,
    String? until,
    String? after,
  }) async {
    final json = await _post(
      '/terminals/sync/pull',
      {'cursor': cursor, 'until': until, 'after': after},
      accessToken: accessToken,
      requestTimeout: pullTimeout,
    );
    return PullPage.fromJson(json);
  }

  @override
  Future<void> registerFiscalKey({required String accessToken, required String publicKey, required String signature}) async {
    await _post('/terminals/nfce/key', {'publicKey': publicKey, 'signature': signature}, accessToken: accessToken);
  }

  @override
  Future<Map<String, dynamic>> nfceCredentials({required String accessToken}) =>
      _post('/terminals/nfce/credentials', const {}, accessToken: accessToken);

  /// A central fala com a Sefaz (até 30 s por chamada): o tempo de espera é maior que o normal.
  @override
  Future<Map<String, dynamic>> cancelNfce({
    required String accessToken,
    required String documentId,
    required String reason,
    required String supervisorId,
  }) =>
      _post(
        '/terminals/fiscal-documents/${Uri.encodeComponent(documentId)}/cancel',
        {'reason': reason, 'supervisorId': supervisorId},
        accessToken: accessToken,
        requestTimeout: const Duration(seconds: 120),
      );

  @override
  Future<PullItem> createCustomer({required String accessToken, required Map<String, Object?> data}) async {
    final json = await _post('/terminals/customers', data, accessToken: accessToken);
    return PullItem(type: 'customer', id: json['id'] as String, data: json['data'] as Map<String, dynamic>?);
  }

  @override
  Future<Map<String, dynamic>> lookupCnpj({required String accessToken, required String operatorId, required String cnpj}) =>
      _post('/terminals/customers/cnpj', {'operatorId': operatorId, 'cnpj': cnpj}, accessToken: accessToken);

  static Map<String, bool> _consents(Object? json) =>
      {for (final entry in ((json as Map?) ?? const {}).entries) entry.key as String: entry.value == true};

  @override
  Future<({PullItem customer, Map<String, bool> consents})> updateCustomer({
    required String accessToken,
    required String customerId,
    required Map<String, Object?> data,
  }) async {
    final json = await _post('/terminals/customers/${Uri.encodeComponent(customerId)}/update', data, accessToken: accessToken);
    return (
      customer: PullItem(type: 'customer', id: customerId, data: json['data'] as Map<String, dynamic>?),
      consents: _consents(json['consents']),
    );
  }

  @override
  Future<Map<String, bool>> customerConsents({required String accessToken, required String customerId, required String operatorId}) async =>
      _consents(await _post('/terminals/customers/${Uri.encodeComponent(customerId)}/consents', {'operatorId': operatorId}, accessToken: accessToken));

  @override
  Future<PullItem> saveCustomerContact({
    required String accessToken,
    required String customerId,
    required String operatorId,
    required String kind,
    String? contactId,
    required Map<String, Object?> data,
  }) async {
    final json = await _post(
      '/terminals/customers/${Uri.encodeComponent(customerId)}/contacts',
      {'operatorId': operatorId, 'kind': kind, 'contactId': contactId, 'data': data},
      accessToken: accessToken,
    );
    return PullItem(type: 'customer', id: customerId, data: json);
  }

  @override
  Future<PullItem> creditAction({
    required String accessToken,
    required String customerId,
    required String operatorId,
    required String kind,
    required Map<String, Object?> data,
  }) async {
    final json = await _post(
      '/terminals/customers/${Uri.encodeComponent(customerId)}/credit',
      {'operatorId': operatorId, 'kind': kind, 'data': data},
      accessToken: accessToken,
    );
    return PullItem(type: 'customer', id: customerId, data: json);
  }

  @override
  Future<Map<String, dynamic>> deliveryFee({required String accessToken, required Map<String, Object?> data}) =>
      _post('/terminals/flow/delivery-fee', data, accessToken: accessToken, requestTimeout: const Duration(seconds: 60));

  @override
  Future<Map<String, dynamic>> deliveries({required String accessToken}) async {
    final json = await _request('/terminals/deliveries', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<String> webUrl({required String accessToken}) async {
    final json = await _request('/terminals/web-url', accessToken: accessToken);
    final url = json is Map<String, dynamic> ? json['url'] : null;
    if (url is! String || url.isEmpty) throw const ApiException('FA000');
    return url;
  }

  @override
  Future<Map<String, dynamic>> purchaseRequests({required String accessToken, required String userId}) async {
    final json = await _request('/terminals/purchase-requests?userId=${Uri.encodeQueryComponent(userId)}', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<Map<String, dynamic>> deliverPurchaseRequest({required String accessToken, required String requestId, required String userId}) =>
      _post('/terminals/purchase-requests/${Uri.encodeComponent(requestId)}/deliver', {'userId': userId}, accessToken: accessToken);

  @override
  Future<Map<String, dynamic>> claimDelivery({required String accessToken, required String deliveryId, required String cashSessionId}) =>
      _post('/terminals/deliveries/${Uri.encodeComponent(deliveryId)}/claim', {'cashSessionId': cashSessionId}, accessToken: accessToken);

  @override
  Future<Map<String, dynamic>> correctDeliveryAddress({
    required String accessToken,
    required String deliveryId,
    required String userId,
    required String address,
    String? reference,
  }) =>
      _post('/terminals/deliveries/${Uri.encodeComponent(deliveryId)}/address', {'userId': userId, 'address': address, 'reference': reference},
          accessToken: accessToken);

  @override
  Future<Map<String, dynamic>> postalCode({required String accessToken, required String postalCode}) async {
    final json = await _request('/terminals/postal-codes/${Uri.encodeComponent(postalCode)}', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }

  @override
  Future<List<Map<String, dynamic>>> searchStreets({
    required String accessToken,
    required String state,
    required String city,
    required String cityCode,
    required String query,
  }) async {
    final params = Uri(queryParameters: {'state': state, 'city': city, 'cityCode': cityCode, 'q': query}).query;
    final json = await _request('/terminals/postal-codes?$params', accessToken: accessToken);
    if (json is! List) throw const ApiException('FA000');
    return json.whereType<Map<String, dynamic>>().toList();
  }

  @override
  Future<List<Map<String, dynamic>>> cityPostalCodes({required String accessToken, String? afterAt, String? afterId}) async {
    final params = afterAt == null || afterId == null ? '' : '?${Uri(queryParameters: {'afterAt': afterAt, 'afterId': afterId}).query}';
    final json = await _request('/terminals/postal-codes/city$params', accessToken: accessToken);
    if (json is! List) throw const ApiException('FA000');
    return json.whereType<Map<String, dynamic>>().toList();
  }

  @override
  Future<Map<String, dynamic>> customerHistory({required String accessToken, required String id}) async {
    final json = await _request('/terminals/customers/${Uri.encodeComponent(id)}/history', accessToken: accessToken);
    if (json is! Map<String, dynamic>) throw const ApiException('FA000');
    return json;
  }
}
