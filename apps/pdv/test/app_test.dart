import 'dart:async';
import 'dart:io';

import 'package:farmaerp_pdv/core/secret_store.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:farmaerp_pdv/terminal/terminal_controller.dart';
import 'package:farmaerp_pdv/terminal/terminal_identity.dart';
import 'package:farmaerp_pdv/terminal/terminal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:print_share/print_share.dart' show PrintServerIdentity;

class MemoryStore implements SecretStore {
  final values = <String, String>{};

  @override
  String kind = 'system';

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// API simulada: cada teste define a situação do terminal.
class FakeApi implements TerminalApi {
  @override
  Future<void> introducePrintServer({required String accessToken, required PrintServerIdentity identity}) async {}

  @override
  Future<void> saveCustomerPin({required String accessToken, required String customerId, required String operatorId, required String pin}) async =>
      throw const ApiException('FA001');

  @override
  Future<Map<String, dynamic>> customerBalances({required String accessToken, required String customerId, required String pin}) async =>
      throw const ApiException('FA001');

  @override
  Future<({String pinHash, DateTime pinSetAt})> changeUserPin({
    required String accessToken,
    required String userId,
    required String currentPin,
    required String newPin,
  }) async => throw const ApiException('FA001');

  String pairingState = 'waiting';
  String terminalState = 'pending';
  String code = 'K7M2XQ9P';
  Object? failure;
  Object? heartbeatFailure;
  /// Segura o sinal de vida até completar (etapa em andamento).
  Completer<void>? heartbeatGate;
  int heartbeats = 0;
  int? terminalNumber = 2;
  int logins = 0;
  int creations = 0;
  String? lastKeyStorage;
  String? lastPublicKey;
  DateTime tokenExpiresAt = DateTime(2030);
  DateTime? lastSyncAt;
  int? outboxPending;

  /// Respostas da subida: lista de PushResult ou exceção. Vazia: tudo aplicado.
  final pushResponses = <Object>[];
  final pushCalls = <List<OutboxItem>>[];

  /// Clientes da central: a busca devolve todos; o detalhe vem de [customerData].
  final searchResults = <CustomerSummary>[];
  final customerData = <String, Map<String, dynamic>?>{};
  Object? customerFailure;
  final searchQueries = <String>[];

  /// Respostas da descida, em ordem: PullPage ou exceção. Vazia: nada mudou.
  final pullResponses = <Object>[];
  final pullCalls = <({String? cursor, String? until, String? after, String token})>[];

  void _maybeFail() {
    if (failure != null) throw failure!;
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
    _maybeFail();
    creations += 1;
    lastKeyStorage = keyStorage;
    lastPublicKey = publicKey;
    return PairingRequest(requestId: 'req-$creations', code: code);
  }

  @override
  Future<PairingStatus> pairingStatus({
    required String requestId,
    required String publicKey,
  }) async {
    _maybeFail();
    return PairingStatus(
      status: pairingState,
      terminalId: pairingState == 'claimed' ? 'term-1' : null,
      terminalStatus: pairingState == 'claimed' ? terminalState : null,
    );
  }

  @override
  Future<String> challenge(String terminalId) async {
    _maybeFail();
    return 'desafio';
  }

  @override
  Future<AccessToken> token({
    required String challenge,
    required String signature,
  }) async {
    _maybeFail();
    logins += 1;
    return AccessToken(value: 'token-$logins', expiresAt: tokenExpiresAt);
  }

  @override
  Future<int?> heartbeat({
    required String accessToken,
    required String appVersion,
    DateTime? lastSyncAt,
    int? outboxPending,
  }) async {
    _maybeFail();
    if (heartbeatGate != null) await heartbeatGate!.future;
    if (heartbeatFailure != null) throw heartbeatFailure!;
    heartbeats += 1;
    this.lastSyncAt = lastSyncAt;
    this.outboxPending = outboxPending;
    return terminalNumber;
  }

  @override
  Future<List<CustomerSummary>> searchCustomers({
    required String accessToken,
    required String query,
  }) async {
    _maybeFail();
    if (customerFailure != null) throw customerFailure!;
    searchQueries.add(query);
    return List.of(searchResults);
  }

  @override
  Future<PullItem> customer({
    required String accessToken,
    required String id,
  }) async {
    _maybeFail();
    if (customerFailure != null) throw customerFailure!;
    if (!customerData.containsKey(id)) throw const ApiException('FA006');
    return PullItem(type: 'customer', id: id, data: customerData[id]);
  }

  /// Estoque nas filiais: lista fixa, ou exceção.
  Object networkResponse = const <Map<String, dynamic>>[];

  Object productSalesResponse = const <Map<String, dynamic>>[];

  @override
  Future<List<Map<String, dynamic>>> productSales({required String accessToken, required String operatorId, required String productId}) async {
    _maybeFail();
    final response = productSalesResponse;
    if (response is List<Map<String, dynamic>>) return response;
    throw response;
  }

  @override
  Future<Map<String, dynamic>> competitorPrices({required String accessToken, required String operatorId, required String productId}) async {
    _maybeFail();
    return {'city': null, 'state': null, 'items': const []};
  }

  @override
  Future<List<Map<String, dynamic>>> networkStock({required String accessToken, required String productId}) async {
    _maybeFail();
    final response = networkResponse;
    if (response is List<Map<String, dynamic>>) return response;
    throw response;
  }

  /// Devolução: venda por código e documento para a sangria; resposta por código, ou exceção.
  final saleForReturnResponse = <String, Object>{};
  final returnDocumentResponse = <String, Object>{};
  final returnCreditResponse = <String, Object>{};

  @override
  Future<Map<String, dynamic>> saleForReturn({required String accessToken, required String code}) async {
    _maybeFail();
    final response = saleForReturnResponse[code] ?? const ApiException('FA891');
    if (response is Map<String, dynamic>) return response;
    throw response;
  }

  @override
  Future<Map<String, dynamic>> returnDocument({required String accessToken, required String code}) async {
    _maybeFail();
    final response = returnDocumentResponse[code] ?? const ApiException('FA896');
    if (response is Map<String, dynamic>) return response;
    throw response;
  }

  @override
  Future<Map<String, dynamic>> returnCredit({required String accessToken, required String code}) async {
    _maybeFail();
    final response = returnCreditResponse[code] ?? const ApiException('FA872');
    if (response is Map<String, dynamic>) return response;
    throw response;
  }

  /// Cashback por cliente; [cashbackFailure] simula a falta de internet.
  final cashbackBalances = <String, Map<String, dynamic>>{};
  Object? cashbackFailure;
  final reservations = <String, double>{};
  final released = <String>[];

  @override
  Future<Map<String, dynamic>> cashback({required String accessToken, required String customerId}) async {
    if (cashbackFailure != null) throw cashbackFailure!;
    return cashbackBalances[customerId] ?? (throw const ApiException('FA006'));
  }

  @override
  Future<Map<String, dynamic>> cashbackReserve({
    required String accessToken,
    required String customerId,
    required double amount,
    required double saleTotal,
  }) async {
    if (cashbackFailure != null) throw cashbackFailure!;
    final balance = cashbackBalances[customerId];
    if (balance == null) throw const ApiException('FA006');
    if (amount > (balance['available'] as num)) throw const ApiException('FA850');
    final id = '019a0000-0000-7000-8000-0000000${(900 + reservations.length).toString().padLeft(5, '0')}';
    reservations[id] = amount;
    balance['available'] = (balance['available'] as num) - amount;
    return {'reservation_id': id, 'balance': balance['available']};
  }

  @override
  Future<void> cashbackRelease({required String accessToken, required String reservationId}) async {
    if (cashbackFailure != null) throw cashbackFailure!;
    released.add(reservationId);
  }

  /// Cupons de desconto pelo código, como a central responde; [couponFailure] simula a falta de internet.
  final coupons = <String, Map<String, dynamic>>{};
  Object? couponFailure;
  final couponCustomers = <String?>[];
  final couponReleased = <String>[];

  /// Cupons ganhos com a venda e o que o caixa perguntou.
  List<Map<String, dynamic>> earnedCoupons = const [];
  void Function()? onAward;
  final awardAsks = <({String saleId, String customerId, List<Map<String, Object?>> items})>[];

  /// DVA: saldo da loja em reais e o que os lançamentos mandaram; [dvaFailure] simula a falta de internet.
  double dvaRemaining = 100;
  double? dvaMax;
  Object? dvaFailure;
  List<Map<String, dynamic>> dvaCompetitors = [{'id': 'c1', 'name': 'REDE DO CENTRO'}];
  final dvaReserves = <Map<String, Object?>>[];
  final dvaReleased = <String>[];

  @override
  Future<Map<String, dynamic>> dvaOptions({required String accessToken, required String userId, required String saleRef}) async {
    if (dvaFailure != null) throw dvaFailure!;
    final max = dvaMax;
    return {
      'competitors': dvaCompetitors, 'remaining': dvaRemaining, 'max_per_sale': max,
      'available': max == null || max > dvaRemaining ? dvaRemaining : max,
    };
  }

  @override
  Future<Map<String, dynamic>> dvaReserve({required String accessToken, required Map<String, Object?> data}) async {
    if (dvaFailure != null) throw dvaFailure!;
    dvaReserves.add(data);
    return {'reservation_id': 'dva-${dvaReserves.length}', 'amount': data['amount'], 'remaining': dvaRemaining - (data['amount']! as double)};
  }

  @override
  Future<void> dvaRelease({required String accessToken, required List<String> reservationIds}) async {
    if (dvaFailure != null) throw dvaFailure!;
    dvaReleased.addAll(reservationIds);
  }

  @override
  Future<Map<String, dynamic>> couponReserve({required String accessToken, required String code, String? customerId}) async {
    if (couponFailure != null) throw couponFailure!;
    final coupon = coupons[code] ?? (throw const ApiException('FA832'));
    if (coupon['once_per_customer'] == true && customerId == null) throw const ApiException('FA452');
    couponCustomers.add(customerId);
    return {...coupon, 'code': code, 'reservation_id': 'reserva-${couponCustomers.length}'};
  }

  @override
  Future<void> couponRelease({required String accessToken, required String reservationId}) async {
    if (couponFailure != null) throw couponFailure!;
    couponReleased.add(reservationId);
  }

  @override
  Future<List<Map<String, dynamic>>> couponAward({
    required String accessToken,
    required String saleId,
    required String customerId,
    required List<Map<String, Object?>> items,
  }) async {
    if (couponFailure != null) throw couponFailure!;
    onAward?.call();
    awardAsks.add((saleId: saleId, customerId: customerId, items: items));
    return earnedCoupons;
  }

  /// PBM: programas da loja, percentual por produto e o que foi pedido; [pbmFailure] simula a falta
  /// de internet; [pbmConfirmFailure], a falha só na confirmação.
  List<Map<String, dynamic>> pbmProgramList = const [];
  final pbmPercent = <String, int>{};
  Object? pbmFailure;
  Object? pbmConfirmFailure;
  final pbmRequests = <Map<String, Object?>>[];
  final pbmConfirmed = <String, String>{};
  final pbmUndone = <String>[];

  @override
  Future<List<Map<String, dynamic>>> pbmPrograms({required String accessToken}) async {
    if (pbmFailure != null) throw pbmFailure!;
    return pbmProgramList;
  }

  @override
  Future<Map<String, dynamic>> pbmAuthorize({
    required String accessToken,
    required String programId,
    required String beneficiary,
    required List<Map<String, Object?>> items,
  }) async {
    if (pbmFailure != null) throw pbmFailure!;
    pbmRequests.add({'programId': programId, 'beneficiary': beneficiary, 'items': items});
    if (beneficiary.endsWith('0')) throw const ApiException('FA794');
    final accepted = [
      for (final item in items)
        if (pbmPercent.containsKey(item['productId']))
          {
            'productId': item['productId'],
            'quantity': item['quantity'],
            'listPrice': item['unitPrice'],
            'pbmPrice': (((item['unitPrice']! as num) * (100 - pbmPercent[item['productId']]!)).round()) / 100,
          },
    ];
    if (accepted.isEmpty) throw const ApiException('FA796');
    final id = '019a0000-0000-7000-8000-0000000${(800 + pbmRequests.length).toString().padLeft(5, '0')}';
    return {'id': id, 'externalId': 'TESTE-${pbmRequests.length}', 'items': accepted};
  }

  @override
  Future<void> pbmConfirm({required String accessToken, required String authorizationId, required String saleId}) async {
    if (pbmFailure != null) throw pbmFailure!;
    if (pbmConfirmFailure != null) throw pbmConfirmFailure!;
    pbmConfirmed[authorizationId] = saleId;
  }

  @override
  Future<void> pbmUndo({required String accessToken, required String authorizationId, required String reason}) async {
    if (pbmFailure != null) throw pbmFailure!;
    pbmUndone.add(authorizationId);
  }

  /// Orçamentos da loja: lista e busca; [quoteResponse] por chave, ou exceção.
  List<Map<String, dynamic>> openQuoteList = const [];
  final quoteResponse = <String, Object>{};
  final quoteKeys = <String>[];

  @override
  Future<List<Map<String, dynamic>>> openQuotes({required String accessToken}) async {
    _maybeFail();
    return openQuoteList;
  }

  /// Liberação à distância: o que o caixa pediu e a resposta (um ApiException é lançado).
  final releaseCalls = <({String path, Map<String, Object?>? body})>[];
  Object? Function(String path, Map<String, Object?>? body) releaseReply = (_, _) => null;

  @override
  Future<Object?> releaseRequest({required String accessToken, required String path, Map<String, Object?>? body}) async {
    releaseCalls.add((path: path, body: body));
    final reply = releaseReply(path, body);
    if (reply is ApiException) throw reply;
    return reply;
  }

  /// Separação: o que o caixa pediu e a resposta (por caminho, ou a função).
  final separationCalls = <({String path, Map<String, Object?>? body})>[];
  Object? Function(String path, Map<String, Object?>? body) separationReply = (_, _) => null;

  @override
  Future<Object?> separation({required String accessToken, required String path, Map<String, Object?>? body}) async {
    separationCalls.add((path: path, body: body));
    final reply = separationReply(path, body);
    if (reply is ApiException) throw reply;
    return reply;
  }

  @override
  Future<Map<String, dynamic>> saleSearch({required String accessToken, required String userId, required Map<String, String> filter}) async {
    _maybeFail();
    return {'rows': <Map<String, dynamic>>[], 'truncated': false};
  }

  @override
  Future<Map<String, dynamic>> saleSearchDetail({required String accessToken, required String userId, required String kind, required String id}) async {
    _maybeFail();
    return {};
  }

  @override
  Future<Map<String, dynamic>> saleSearchPrint({required String accessToken, required String userId, required String saleId, required String print}) async {
    _maybeFail();
    return {};
  }

  @override
  Future<Map<String, dynamic>> quote({required String accessToken, required String key}) async {
    _maybeFail();
    quoteKeys.add(key);
    final response = quoteResponse[key] ?? const ApiException('FA885');
    if (response is Map<String, dynamic>) return response;
    throw response;
  }

  @override
  Future<List<PushResult>> push({
    required String accessToken,
    required List<OutboxItem> items,
  }) async {
    _maybeFail();
    pushCalls.add(items);
    if (pushResponses.isEmpty) {
      return [for (final item in items) PushResult(id: item.id, status: 'applied')];
    }
    final next = pushResponses.removeAt(0);
    if (next is List<PushResult>) return next;
    throw next;
  }

  /// Histórico por cliente; [historyFailure] simula a falta de internet.
  final customerHistories = <String, Map<String, dynamic>>{};
  Object? historyFailure;

  @override
  Future<Map<String, dynamic>> customerHistory({required String accessToken, required String id}) async {
    if (historyFailure != null) throw historyFailure!;
    final history = customerHistories[id];
    if (history == null) throw const ApiException('FA006');
    return history;
  }

  /// Cadastros recebidos; [createFailure] simula a recusa (ex.: FA901) ou a falta de internet.
  final createdCustomers = <Map<String, Object?>>[];
  Object? createFailure;

  /// Consulta do CNPJ: o que a central devolve (ou a falha), e o que foi pedido.
  Map<String, dynamic>? cnpjData;
  ApiException? cnpjFailure;
  final cnpjLookups = <Map<String, String>>[];

  @override
  Future<Map<String, dynamic>> lookupCnpj({required String accessToken, required String operatorId, required String cnpj}) async {
    cnpjLookups.add({'operatorId': operatorId, 'cnpj': cnpj});
    if (cnpjFailure != null) throw cnpjFailure!;
    return cnpjData ?? (throw const ApiException('FA907'));
  }

  @override
  Future<PullItem> createCustomer({required String accessToken, required Map<String, Object?> data}) async {
    if (createFailure != null) throw createFailure!;
    createdCustomers.add(data);
    const id = '019a0000-0000-7000-8000-0000000000c1';
    customerData[id] = {
      'code': 90, 'person_type': data['personType'] ?? 'individual', 'name': data['name'], 'trade_name': data['tradeName'],
      'document': data['document'], 'phone': data['phone'], 'birth_date': data['birthDate'], 'city': data['city'], 'state': data['state'],
      'state_registration': data['stateRegistration'], 'ie_indicator': data['ieIndicator'] == null ? null : int.parse(data['ieIndicator']! as String),
    };
    return PullItem(type: 'customer', id: id, data: customerData[id]);
  }

  /// Correções de cadastro feitas pelo caixa e os consentimentos que a central devolve.
  final updatedCustomers = <Map<String, Object?>>[];
  Map<String, bool> consents = {'cashback': false, 'marketing': false, 'purchase_email': false};
  ApiException? updateFailure;

  @override
  Future<({PullItem customer, Map<String, bool> consents})> updateCustomer({
    required String accessToken,
    required String customerId,
    required Map<String, Object?> data,
  }) async {
    if (updateFailure != null) throw updateFailure!;
    updatedCustomers.add({'customerId': customerId, ...data});
    final current = Map<String, dynamic>.from(customerData[customerId] ?? {'code': 90, 'person_type': 'individual'});
    current.addAll({
      'name': data['name'], 'document': (data['document']! as String).replaceAll(RegExp(r'[^0-9A-Za-z]'), ''),
      'email': data['email'], 'birth_date': data['birthDate'], 'trade_name': data['tradeName'],
    });
    customerData[customerId] = current;
    final sent = (data['consents'] as Map?) ?? const {};
    consents = {
      'cashback': sent['cashback'] as bool? ?? consents['cashback']!,
      'marketing': sent['marketing'] as bool? ?? consents['marketing']!,
      'purchase_email': sent['purchaseEmail'] as bool? ?? consents['purchase_email']!,
    };
    return (customer: PullItem(type: 'customer', id: customerId, data: current), consents: consents);
  }

  @override
  Future<Map<String, bool>> customerConsents({required String accessToken, required String customerId, required String operatorId}) async {
    if (updateFailure != null) throw updateFailure!;
    return consents;
  }

  /// Endereços e telefones gravados pelo caixa, CEPs da central e a falha (sem internet).
  final savedContacts = <Map<String, Object?>>[];
  final postalCodes = <String, Map<String, dynamic>>{};
  final streets = <Map<String, dynamic>>[];
  final cityCodes = <Map<String, dynamic>>[];
  ApiException? postalFailure;
  int postalLookups = 0;

  /// Ações do crediário pedidas pelo caixa, o cliente que a central devolve e a falha.
  final creditActions = <Map<String, Object?>>[];
  Map<String, dynamic>? creditActionResult;
  ApiException? creditActionFailure;

  @override
  Future<PullItem> creditAction({
    required String accessToken,
    required String customerId,
    required String operatorId,
    required String kind,
    required Map<String, Object?> data,
  }) async {
    if (creditActionFailure != null) throw creditActionFailure!;
    creditActions.add({'customerId': customerId, 'operatorId': operatorId, 'kind': kind, 'data': data});
    return PullItem(type: 'customer', id: customerId, data: creditActionResult ?? customerData[customerId]);
  }

  @override
  Future<PullItem> saveCustomerContact({
    required String accessToken,
    required String customerId,
    required String operatorId,
    required String kind,
    String? contactId,
    required Map<String, Object?> data,
  }) async {
    if (createFailure != null) throw createFailure!;
    savedContacts.add({'customerId': customerId, 'operatorId': operatorId, 'kind': kind, 'contactId': contactId, 'data': data});
    final current = Map<String, dynamic>.from(customerData[customerId] ?? {'name': 'Cliente', 'person_type': 'individual'});
    final key = kind == 'address' ? 'addresses' : kind == 'social' ? 'socials' : 'phones';
    final list = [for (final item in (current[key] as List? ?? const [])) Map<String, dynamic>.from(item as Map)];
    final saved = {
      'id': contactId ?? '019a0000-0000-7000-8000-00000000a${list.length.toString().padLeft(3, '0')}',
      if (kind != 'social') 'is_primary': list.isEmpty || data['isPrimary'] == true,
      if (kind == 'address') ...{
        'label': data['label'], 'postal_code': data['postalCode'], 'street': data['street'], 'street_number': data['streetNumber'],
        'complement': data['complement'], 'district': data['district'], 'city': data['city'], 'city_code': data['cityCode'],
        'state': data['state'], 'reference': data['reference'],
      } else if (kind == 'social') ...{'network': data['network'], 'handle': data['handle']}
      else ...{'label': data['label'], 'number': data['number'], 'whatsapp': data['whatsapp'] == true},
    };
    if (saved['is_primary'] == true) {
      for (final item in list) {
        item['is_primary'] = false;
      }
    }
    list.removeWhere((item) => item['id'] == saved['id']);
    list.insert(saved['is_primary'] == true ? 0 : list.length, saved);
    current[key] = list;
    customerData[customerId] = current;
    return PullItem(type: 'customer', id: customerId, data: current);
  }

  /// Entregas da loja e os pedidos para iniciar a baixa (e a falha, quando houver).
  Map<String, dynamic> deliveryList = {'deliveries': <Map<String, dynamic>>[], 'flow_orders': <Map<String, dynamic>>[]};
  ApiException? deliveryFailure;
  final claims = <Map<String, String>>[];

  @override
  Future<Map<String, dynamic>> purchaseRequests({required String accessToken, required String userId}) async => {'requests': const []};

  @override
  Future<Map<String, dynamic>> deliverPurchaseRequest({required String accessToken, required String requestId, required String userId}) async =>
      {'id': requestId, 'status': 'delivered'};

  ApiException? webFailure;
  String webAddress = 'https://retaguarda.teste/';
  var webAsked = 0;

  @override
  Future<String> webUrl({required String accessToken}) async {
    webAsked++;
    if (webFailure != null) throw webFailure!;
    return webAddress;
  }

  @override
  Future<Map<String, dynamic>> deliveries({required String accessToken}) async {
    if (deliveryFailure != null) throw deliveryFailure!;
    return deliveryList;
  }

  /// Endereço corrigido: o que o caixa mandou e a resposta (ou a falha).
  final addressCorrections = <Map<String, Object?>>[];
  Object addressReply = {'outcome': 'sent'};

  @override
  Future<Map<String, dynamic>> correctDeliveryAddress({
    required String accessToken,
    required String deliveryId,
    required String userId,
    required String address,
    String? reference,
  }) async {
    addressCorrections.add({'deliveryId': deliveryId, 'userId': userId, 'address': address, 'reference': reference});
    final reply = addressReply;
    if (reply is ApiException) throw reply;
    return reply as Map<String, dynamic>;
  }

  @override
  Future<Map<String, dynamic>> claimDelivery({required String accessToken, required String deliveryId, required String cashSessionId}) async {
    if (deliveryFailure != null) throw deliveryFailure!;
    claims.add({'deliveryId': deliveryId, 'cashSessionId': cashSessionId});
    return {'id': deliveryId, 'settle_session_id': cashSessionId};
  }

  /// Taxa de entrega: o que o Flow responde (ou a falha) e o que foi pedido.
  Map<String, dynamic>? feeAnswer;
  ApiException? feeFailure;
  Completer<void>? feeGate;
  final feeRequests = <Map<String, Object?>>[];

  @override
  Future<Map<String, dynamic>> deliveryFee({required String accessToken, required Map<String, Object?> data}) async {
    feeRequests.add(data);
    if (feeGate != null) await feeGate!.future;
    if (feeFailure != null) throw feeFailure!;
    return feeAnswer ?? (throw const ApiException('FA684'));
  }

  @override
  Future<Map<String, dynamic>> postalCode({required String accessToken, required String postalCode}) async {
    postalLookups++;
    if (postalFailure != null) throw postalFailure!;
    return postalCodes[postalCode] ?? (throw const ApiException('FA680'));
  }

  @override
  Future<List<Map<String, dynamic>>> searchStreets({
    required String accessToken,
    required String state,
    required String city,
    required String cityCode,
    required String query,
  }) async {
    if (postalFailure != null) throw postalFailure!;
    return streets;
  }

  @override
  Future<List<Map<String, dynamic>>> cityPostalCodes({required String accessToken, String? afterAt, String? afterId}) async {
    if (postalFailure != null) throw postalFailure!;
    if (afterId == null) return cityCodes;
    final index = cityCodes.indexWhere((row) => row['id'] == afterId);
    return cityCodes.sublist(index + 1);
  }

  @override
  Future<void> registerFiscalKey({required String accessToken, required String publicKey, required String signature}) async {}

  @override
  Future<Map<String, dynamic>> nfceCredentials({required String accessToken}) async => throw const ApiException('FA730');

  /// Pedidos de cancelamento recebidos; a resposta (ou o erro) é a do teste.
  final cancels = <Map<String, String>>[];
  Map<String, dynamic> cancelAnswer = const {'cash': 0, 'cash_refund': 'none'};
  Object? cancelFailure;

  @override
  Future<Map<String, dynamic>> cancelNfce({
    required String accessToken,
    required String documentId,
    required String reason,
    required String supervisorId,
  }) async {
    cancels.add({'document': documentId, 'reason': reason, 'supervisor': supervisorId});
    if (cancelFailure != null) throw cancelFailure!;
    return cancelAnswer;
  }

  @override
  Future<PullPage> pull({
    required String accessToken,
    String? cursor,
    String? until,
    String? after,
  }) async {
    _maybeFail();
    pullCalls.add((cursor: cursor, until: until, after: after, token: accessToken));
    if (pullResponses.isEmpty) {
      return PullPage(format: 1, until: until ?? cursor ?? '1', items: const []);
    }
    final next = pullResponses.removeAt(0);
    if (next is PullPage) return next;
    throw next;
  }
}

void main() {
  late FakeApi api;
  late MemoryStore store;

  TerminalController newController() => TerminalController(
    api: api,
    store: store,
    platform: 'windows',
    deviceName: 'CAIXA-01',
    appVersion: '0.1.0',
    // Intervalo longo: os testes avançam com tick().
    pollInterval: const Duration(hours: 1),
    heartbeatInterval: const Duration(hours: 1),
    clock: () => DateTime(2026, 11, 4, 12),
  );

  setUp(() {
    api = FakeApi();
    store = MemoryStore();
  });

  Future<TerminalController> ready() async {
    final controller = newController();
    addTearDown(controller.dispose);
    await controller.start();
    api
      ..pairingState = 'claimed'
      ..terminalState = 'active';
    await controller.tick();
    expect(controller.phase, TerminalPhase.ready);
    return controller;
  }

  group('identidade', () {
    test('a assinatura em Dart é igual à gerada em Node', () async {
      // Mesma semente e mensagem de apps/api/src/terminals/terminal-crypto.spec.ts.
      final identity = await TerminalIdentity.fromSeed(List.filled(32, 7));
      expect(
        identity.publicKey,
        '6kpsY-KcUgq-9VB7Ey7F-ZVHdq6-vnuSQh7qaRRG0iw',
      );
      expect(
        await identity.sign('farmaerp-teste'),
        'ns1zZWcdS4PAAice6923Vixl18j7ZsHMVMMM_ke9q0jpurM8deQSs1XJd-AGLi7752Jks95zW04JeScuqMFJCg',
      );
    });

    test('mantém a mesma chave entre aberturas', () async {
      final first = await TerminalIdentity.loadOrCreate(store);
      final second = await TerminalIdentity.loadOrCreate(store);
      expect(second.publicKey, first.publicKey);
      expect(first.publicKey, hasLength(43));
    });

    test('gera outra chave depois de apagar', () async {
      final first = await TerminalIdentity.loadOrCreate(store);
      await TerminalIdentity.erase(store);
      final second = await TerminalIdentity.loadOrCreate(store);
      expect(second.publicKey, isNot(first.publicKey));
    });
  });

  group('pareamento', () {
    test('mostra o código formatado e informa a guarda da chave', () async {
      store.kind = 'file';
      final controller = newController();
      addTearDown(controller.dispose);
      await controller.start();

      expect(controller.phase, TerminalPhase.showingCode);
      expect(controller.displayCode, 'K7M2-XQ9P');
      expect(api.lastKeyStorage, 'file');
    });

    test('passa por aguardando aprovação até ficar pronto', () async {
      final controller = newController();
      addTearDown(controller.dispose);
      await controller.start();

      api.pairingState = 'claimed';
      await controller.tick();
      expect(controller.phase, TerminalPhase.awaitingApproval);
      expect(controller.displayCode, isNull);

      api.terminalState = 'active';
      await controller.tick();
      expect(controller.phase, TerminalPhase.ready);
      expect(api.heartbeats, 1);
    });

    test('código expirado gera outro automaticamente', () async {
      final controller = newController();
      addTearDown(controller.dispose);
      await controller.start();

      api
        ..pairingState = 'expired'
        ..code = 'ABCD2345';
      await controller.tick();

      expect(controller.phase, TerminalPhase.showingCode);
      expect(controller.displayCode, 'ABCD-2345');
      expect(api.creations, 2);
    });

    test('solicitação desconhecida gera outro código', () async {
      final controller = newController();
      addTearDown(controller.dispose);
      await controller.start();

      api.failure = const ApiException('FA301');
      await controller.tick();
      expect(controller.phase, TerminalPhase.showingCode);
    });

    test('recusado na aprovação vai para revogado', () async {
      final controller = newController();
      addTearDown(controller.dispose);
      await controller.start();

      api
        ..pairingState = 'claimed'
        ..terminalState = 'revoked';
      await controller.tick();
      expect(controller.phase, TerminalPhase.revoked);
    });

    test('sem conexão ao abrir, avisa e tenta de novo', () async {
      api.failure = const ApiException('FA001', traceId: '019a-abcdef12');
      final controller = newController();
      addTearDown(controller.dispose);
      await controller.start();

      expect(controller.online, isFalse);
      expect(controller.notice?.message, 'Sistema indisponível no momento.');

      api.failure = null;
      await controller.tick();
      expect(controller.phase, TerminalPhase.showingCode);
      expect(controller.online, isTrue);
      expect(controller.notice, isNull);
    });

    test('sem conexão enquanto aguarda, mantém o código na tela', () async {
      final controller = newController();
      addTearDown(controller.dispose);
      await controller.start();

      api.failure = const ApiException('FA001');
      await controller.tick();
      expect(controller.phase, TerminalPhase.showingCode);
      expect(controller.displayCode, 'K7M2-XQ9P');
      expect(controller.online, isFalse);
    });

    test('ao reabrir aguardando, busca o código de novo', () async {
      final first = newController();
      await first.start();
      first.dispose();

      final second = newController();
      addTearDown(second.dispose);
      await second.start();
      expect(second.phase, TerminalPhase.showingCode);
      expect(second.displayCode, 'K7M2-XQ9P');
    });

    test('ao reabrir, descobre que foi aprovado enquanto estava fechado', () async {
      final first = newController();
      await first.start();
      first.dispose();

      api
        ..pairingState = 'claimed'
        ..terminalState = 'active';
      final second = newController();
      addTearDown(second.dispose);
      await second.start();
      expect(second.phase, TerminalPhase.ready);
    });
  });

  group('sinal de vida', () {
    test('reaproveita o token enquanto ele vale', () async {
      final controller = await ready();
      await controller.tick();
      await controller.tick();
      expect(api.heartbeats, 3);
      expect(api.logins, 1);
    });

    test('renova o token perto do vencimento', () async {
      api.tokenExpiresAt = DateTime(2026, 11, 4, 12, 0, 30);
      final controller = await ready();
      api.tokenExpiresAt = DateTime(2030);
      await controller.tick();
      expect(api.logins, 2);
    });

    test('recebe e guarda o número do terminal', () async {
      final controller = await ready();
      expect(controller.terminalNumber, 2);

      api.failure = const ApiException('FA001');
      final reopened = newController();
      addTearDown(reopened.dispose);
      await reopened.start();
      expect(reopened.terminalNumber, 2);
    });

    test('novo cadastro esquece o número antigo', () async {
      final controller = await ready();
      api.heartbeatFailure = const ApiException('FA305');
      await controller.tick();

      api
        ..heartbeatFailure = null
        ..pairingState = 'waiting';
      await controller.startNewPairing();
      expect(controller.terminalNumber, isNull);
    });

    test('bloqueio muda a tela na hora', () async {
      final controller = await ready();
      api.heartbeatFailure = const ApiException('FA304');
      await controller.tick();
      expect(controller.phase, TerminalPhase.blocked);
    });

    test('continua tentando e volta ao ser desbloqueado', () async {
      final controller = await ready();
      api.heartbeatFailure = const ApiException('FA304');
      await controller.tick();

      api.heartbeatFailure = null;
      await controller.tick();
      expect(controller.phase, TerminalPhase.ready);
      expect(controller.notice, isNull);
    });

    test('revogação é definitiva', () async {
      final controller = await ready();
      api.heartbeatFailure = const ApiException('FA305');
      await controller.tick();
      expect(controller.phase, TerminalPhase.revoked);
    });

    test('sem conexão continua pronto, sem parar o caixa', () async {
      final controller = await ready();
      api.heartbeatFailure = const ApiException('FA001');
      await controller.tick();
      expect(controller.phase, TerminalPhase.ready);
      expect(controller.online, isFalse);
    });

    test('token recusado autentica de novo antes de desistir', () async {
      final controller = await ready();
      api.heartbeatFailure = const ApiException('FA306');
      await controller.tick();
      expect(controller.phase, TerminalPhase.ready);

      api.heartbeatFailure = null;
      await controller.tick();
      expect(api.logins, 2);
      expect(controller.phase, TerminalPhase.ready);
    });

    test('terminal não reconhecido com assinatura nova vai para revogado', () async {
      final controller = await ready();
      api.heartbeatFailure = const ApiException('FA306');
      await controller.tick();

      api.failure = const ApiException('FA306');
      await controller.tick();
      expect(controller.phase, TerminalPhase.revoked);
    });

    test('bloqueado continua bloqueado ao reabrir offline', () async {
      final first = await ready();
      api.heartbeatFailure = const ApiException('FA304');
      await first.tick();

      api
        ..heartbeatFailure = null
        ..failure = const ApiException('FA001');
      final second = newController();
      addTearDown(second.dispose);
      await second.start();
      expect(second.phase, TerminalPhase.blocked);
    });

    test('revogado continua revogado ao reabrir', () async {
      final first = await ready();
      api.heartbeatFailure = const ApiException('FA305');
      await first.tick();

      final second = newController();
      addTearDown(second.dispose);
      await second.start();
      expect(second.phase, TerminalPhase.revoked);
    });

    test('novo cadastro usa outra chave', () async {
      final controller = await ready();
      final oldKey = api.lastPublicKey;
      api.heartbeatFailure = const ApiException('FA305');
      await controller.tick();

      api
        ..heartbeatFailure = null
        ..pairingState = 'waiting';
      await controller.startNewPairing();

      expect(controller.phase, TerminalPhase.showingCode);
      expect(api.lastPublicKey, isNot(oldKey));
    });
  });

  group('cliente HTTP', () {
    HttpTerminalApi apiWith(Future<http.Response> Function(http.Request) fn) =>
        HttpTerminalApi(baseUrl: 'http://api', client: MockClient(fn));

    test('envia o ID de rastreio em UUID v7', () async {
      String? trace;
      await apiWith((request) async {
        trace = request.headers['X-Trace-Id'];
        return http.Response('{"challenge":"abc"}', 200);
      }).challenge('term-1');
      expect(trace, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-7')));
    });

    test('usa o código e o rastreio devolvidos pela API', () async {
      final call = apiWith(
        (request) async => http.Response(
          '{"code":"FA304","message":"m","traceId":"x"}',
          403,
        ),
      ).challenge('term-1');
      await expectLater(
        call,
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'FA304')),
      );
    });

    test('resposta que não é JSON vira o erro genérico', () async {
      final call = apiWith(
        (request) async => http.Response('<html>', 502),
      ).challenge('term-1');
      await expectLater(
        call,
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'FA000')),
      );
    });

    test('falha de rede vira FA001', () async {
      final call = apiWith((request) async {
        throw const SocketException('sem rede');
      }).challenge('term-1');
      await expectLater(
        call,
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'FA001')),
      );
    });

    test('envia o token só no sinal de vida', () async {
      String? authorization;
      await apiWith((request) async {
        authorization = request.headers['Authorization'];
        return http.Response('{"status":"active"}', 200);
      }).heartbeat(accessToken: 'abc', appVersion: '0.1.0');
      expect(authorization, 'Bearer abc');
    });
  });

  group('guarda da chave', () {
    late Directory directory;

    setUp(() => directory = Directory.systemTemp.createTempSync('farmaerp_key_'));
    tearDown(() => directory.deleteSync(recursive: true));

    test('arquivo grava, lê e apaga', () async {
      final file = FileSecretStore(File('${directory.path}/terminal.secret'));
      await file.write('a', '1');
      await file.write('b', '2');
      expect(await file.read('a'), '1');
      await file.delete('a');
      expect(await file.read('a'), isNull);
      expect(await file.read('b'), '2');
    });

    test('fora do Linux, usa sempre a guarda do sistema', () async {
      final system = MemoryStore();
      final chosen = await createSecretStore(
        dataDirectory: directory,
        systemStore: system,
        isLinux: false,
      );
      expect(chosen, same(system));
    });

    test('no Linux com chaveiro, usa a guarda do sistema', () async {
      final system = MemoryStore();
      final chosen = await createSecretStore(
        dataDirectory: directory,
        systemStore: system,
        isLinux: true,
      );
      expect(chosen, same(system));
      expect(system.values, isEmpty);
    });

    test('no Linux sem chaveiro, recorre ao arquivo', () async {
      final chosen = await createSecretStore(
        dataDirectory: directory,
        systemStore: _BrokenStore(),
        isLinux: true,
      );
      expect(chosen.kind, 'file');
    });
  });

  group('telas', () {
    Future<void> pump(WidgetTester tester, TerminalController controller) =>
        tester.pumpWidget(
          MaterialApp(home: TerminalScreen(controller: controller)),
        );

    testWidgets('mostra o código e as instruções', (tester) async {
      await tester.runAsync(() async {
        final controller = newController();
        addTearDown(controller.dispose);
        await controller.start();
        await pump(tester, controller);
      });
      await tester.pump();

      expect(findText('K7M2-XQ9P'), findsOneWidget);
      expect(findText('Cadastre este terminal'), findsOneWidget);
    });

    testWidgets('mostra o número do terminal aprovado', (tester) async {
      await tester.runAsync(() async {
        final controller = await ready();
        await pump(tester, controller);
      });
      await tester.pump();

      expect(findText('Terminal número 2'), findsOneWidget);
    });

    testWidgets('mostra o bloqueio com a referência', (tester) async {
      await tester.runAsync(() async {
        final controller = await ready();
        api.heartbeatFailure = const ApiException(
          'FA304',
          traceId: '019a0000-0000-7000-8000-0000a1b2c3d4',
        );
        await controller.tick();
        await pump(tester, controller);
      });
      await tester.pump();

      expect(findText('Terminal bloqueado'), findsOneWidget);
      expect(findText('Código FA304 · Ref. a1b2c3d4'), findsOneWidget);
    });

    testWidgets('revogado oferece novo cadastro', (tester) async {
      await tester.runAsync(() async {
        final controller = await ready();
        api.heartbeatFailure = const ApiException('FA305');
        await controller.tick();
        await pump(tester, controller);
      });
      await tester.pump();

      expect(findText('Fazer novo cadastro'), findsOneWidget);
    });

    testWidgets('avisa quando está sem conexão', (tester) async {
      await tester.runAsync(() async {
        final controller = await ready();
        api.heartbeatFailure = const ApiException('FA001');
        await controller.tick();
        await pump(tester, controller);
      });
      await tester.pump();

      expect(find.byKey(const Key('offline-notice')), findsOneWidget);
      expect(findText('Terminal aprovado'), findsOneWidget);
    });
  });
}

class _BrokenStore implements SecretStore {
  @override
  String get kind => 'system';

  @override
  Future<String?> read(String key) => throw StateError('sem chaveiro');

  @override
  Future<void> write(String key, String value) =>
      throw StateError('sem chaveiro');

  @override
  Future<void> delete(String key) => throw StateError('sem chaveiro');
}
