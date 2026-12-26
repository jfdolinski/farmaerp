import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'errors.dart';
import 'updater.dart';
import 'location.dart';
import 'media.dart';

/// Quem está no app: o que a central devolve em /auth/me.
class StaffUser {
  const StaffUser({required this.id, required this.name, required this.permissions, required this.mustChangePassword});

  factory StaffUser.fromJson(Map<String, dynamic> json) => StaffUser(
    id: json['userId'] as String,
    name: json['name'] as String,
    permissions: {for (final code in json['permissions'] as List) code as String},
    mustChangePassword: json['mustChangePassword'] == true,
  );

  final String id;
  final String name;
  final Set<String> permissions;
  final bool mustChangePassword;

  bool can(String permission) => permissions.contains(permission);
}

/// Conversa do app com a central. Tudo o que a pessoa vê já vem recortado pelo banco conforme as
/// permissões e as filiais dela; o app só mostra.
abstract class StaffApi {
  /// Versão mínima que a central aceita.
  Future<String> minVersion();

  /// Versão liberada do app (nulo: nenhuma liberada ainda).
  Future<AppRelease?> latestRelease();

  /// Entra e devolve o token da sessão e se a senha precisa ser trocada.
  Future<({String token, bool mustChangePassword})> login(String email, String password);

  /// Entrada pelo código de vínculo gerado em "Minha conta", na retaguarda.
  Future<({String token, bool mustChangePassword})> linkLogin(String code);
  Future<void> logout(String token);
  Future<StaffUser> me(String token);
  Future<void> changePassword(String token, String currentPassword, String newPassword);

  /// Metas de faturamento do mês (aaaa-mm), por filial e vendedor.
  Future<Map<String, dynamic>> revenueGoals(String token, String month);

  /// Metas por quantidade, produto e fabricante do mês (aaaa-mm).
  Future<Map<String, dynamic>> targets(String token, String month);

  /// Resumo das comissões no período (datas aaaa-mm-dd).
  Future<Map<String, dynamic>> commissions(String token, String from, String to);

  /// Extrato de um vendedor no período.
  Future<Map<String, dynamic>> commissionStatement(String token, String sellerId, String from, String to);

  /// Pedidos de liberação que a pessoa pode responder (pending) e os respondidos recentes (recent).
  Future<Map<String, dynamic>> releaseRequests(String token);

  /// Motivos padrão das telas (`reason`, `places` e `default_places`).
  Future<List<Map<String, dynamic>>> standardReasons(String token);

  /// Responde um pedido, confirmando com a senha ou com a chave do aparelho autorizado.
  Future<void> answerRelease(String token, String id, {required bool approve, String? reason, String? password, String? deviceId, String? deviceKey});

  /// Autoriza este aparelho a liberar com a digital ou o rosto; a senha confirma.
  Future<void> registerDevice(String token, {required String id, required String name, required String key, required String password});
  Future<void> revokeDevice(String token, String id);

  /// Registra a presença com a posição do celular. Devolve status "registered" (filial e hora) ou
  /// "outside" (filial mais próxima e distância).
  Future<Map<String, dynamic>> registerAttendance(String token, {required String id, required Fix fix});

  /// As últimas presenças da pessoa (entries).
  Future<Map<String, dynamic>> myAttendance(String token);

  /// Recebimento de notas: as filiais em que a pessoa recebe (branches) e os últimos recebimentos dela (recent).
  Future<Map<String, dynamic>> goodsReceiptHome(String token);

  /// Confere a chave lida no DANFE e devolve os dados da nota (fornecedor, número, valor).
  Future<Map<String, dynamic>> checkReceiptKey(String token, {required String branchId, required String accessKey});

  /// Registra a entrega: as notas lidas e os volumes. O mesmo [id] reenviado não grava de novo.
  Future<Map<String, dynamic>> registerGoodsReceipt(
    String token, {
    required String id,
    required String branchId,
    required List<String> accessKeys,
    required int volumes,
  });

  /// Contagem por amostra: as contagens abertas da pessoa (counts), cada uma com os produtos e os
  /// códigos de barras. O saldo do sistema não vem: a contagem é cega.
  Future<Map<String, dynamic>> sampleCounts(String token);

  /// Lança (ou corrige) a quantidade contada de um produto. Devolve quantos faltam (pending) e se acabou (done).
  Future<Map<String, dynamic>> setSampleCountItem(String token, {required String itemId, required num quantity});

  /// Avisos com o app fechado: informa o endereço de aviso deste aparelho, preso à sessão.
  Future<void> registerPushDevice(String token, String address);

  /// Conta uma tela aberta (uso do sistema), só com o código dela.
  Future<void> recordScreen(String token, String screen);

  /// Avisos com o app fechado: este aparelho deixa de receber (ao sair do app).
  Future<void> unregisterPushDevice(String token);

  /// Chamada do suporte tocando ou em andamento para a pessoa (nulo: nenhuma).
  Future<Map<String, dynamic>?> supportCall(String token);

  /// Liga para quem atende a conversa (kind: audio ou video). O mesmo [id] repetido não abre outra
  /// chamada. Devolve a chamada (call) e os servidores de apoio da conexão (iceServers).
  Future<Map<String, dynamic>> startSupportCall(String token, {required String id, required String kind});

  /// A situação da chamada (call) e os recados de conexão do outro lado depois de [after] (signals).
  Future<Map<String, dynamic>> supportCallState(String token, String id, {required int after});

  /// Atende ou recusa a chamada do suporte. Devolve a chamada e os servidores de apoio.
  Future<Map<String, dynamic>> answerSupportCall(String token, String id, {required bool accept});

  /// Deixa um recado de conexão (offer, answer ou candidate) para o outro lado.
  Future<void> sendSupportCallSignal(String token, String id, {required String kind, required String payload});

  /// Desliga a chamada (ou cancela, se ainda toca).
  Future<void> endSupportCall(String token, String id);

  /// Suporte: quantas mensagens do suporte a pessoa ainda não leu.
  Future<int> supportUnread(String token);

  /// Suporte: a situação da conversa (status), até onde o suporte leu (supportReadSeq) e as mensagens
  /// (messages) depois da posição [after]. Com [read], a tela está aberta e tudo fica lido.
  Future<Map<String, dynamic>> supportChat(String token, {int? after, required bool read});

  /// Suporte: envia um texto. O mesmo [id] reenviado não grava de novo. Devolve a mensagem.
  Future<Map<String, dynamic>> sendSupportText(String token, {required String id, required String body});

  /// Suporte: envia imagem, áudio ou vídeo. O mesmo [id] reenviado não grava de novo. Devolve a mensagem.
  Future<Map<String, dynamic>> sendSupportFile(String token, {required String id, required MediaFile file});

  /// Suporte: onde baixar o anexo de uma mensagem, com a sessão.
  SupportAttachment supportAttachment(String token, {required String messageId, required String kind, int? durationSeconds});

  /// Minha escala: os dias publicados da pessoa nos próximos 28 dias (days) e o dia de hoje (today).
  Future<Map<String, dynamic>> mySchedule(String token);

  /// Alertas de vendas abaixo do normal para o horário, dos últimos 7 dias (alerts), nas filiais em
  /// que a pessoa vê as vendas, e o dia de hoje (today).
  Future<Map<String, dynamic>> mySalesAlerts(String token);

  /// Tarefas da pessoa: as abertas dos perfis dela (open), as finalizadas nos últimos dias (done) e
  /// os pontos do mês (month).
  Future<Map<String, dynamic>> myTasks(String token);

  /// Ranking das tarefas do mês ([month] aaaa-mm; nulo = mês atual) nas filiais da pessoa.
  Future<Map<String, dynamic>> taskRanking(String token, String? month);

  /// Inicia a tarefa: a pessoa fica responsável e o prazo começa a contar. Devolve a tarefa.
  Future<Map<String, dynamic>> startTask(String token, String id);

  /// Guarda o preenchimento (respostas do checklist e observação) ou, com [finish], finaliza. Devolve a tarefa.
  Future<Map<String, dynamic>> saveTask(String token, String id, {required Map<String, Object?> answers, String? note, required bool finish});

  /// Anexa foto, vídeo ou áudio à tarefa em andamento. Devolve o identificador do anexo.
  Future<String> sendTaskFile(String token, String taskId, MediaFile file);

  /// Tira um anexo da tarefa em andamento.
  Future<void> removeTaskFile(String token, String fileId);

  /// Onde baixar o anexo de uma tarefa, com a sessão. [kind]: photo, video ou audio.
  SupportAttachment taskAttachment(String token, {required String fileId, required String kind});
}

class HttpStaffApi implements StaffApi {
  HttpStaffApi({
    required this.baseUrl,
    http.Client? client,
    this.timeout = const Duration(seconds: 20),
    this.uploadTimeout = const Duration(minutes: 5),
  }) : _client = client ?? http.Client();

  final String baseUrl;
  final Duration timeout;

  /// Prazo do envio de um anexo.
  final Duration uploadTimeout;
  final http.Client _client;

  Future<Object?> _request(String path, {String? token, Map<String, Object?>? body}) async {
    final headers = {'Content-Type': 'application/json', 'Authorization': ?(token == null ? null : 'Bearer $token')};
    final uri = Uri.parse('$baseUrl$path');
    final http.Response response;
    try {
      response = await (body == null ? _client.get(uri, headers: headers) : _client.post(uri, headers: headers, body: jsonEncode(body)))
          .timeout(timeout);
    } catch (_) {
      throw AppFailure.unavailable;
    }
    return _decode(response);
  }

  /// A resposta da central: o conteúdo, ou o erro dela como falha.
  Object? _decode(http.Response response) {
    Object? json;
    try {
      json = response.body.isEmpty ? null : jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      throw AppFailure.unexpected;
    }
    if (response.statusCode >= 200 && response.statusCode < 300) return json;
    // O erro da central já vem com a mensagem e a ação do catálogo.
    if (json is Map<String, dynamic> && json['code'] is String && json['message'] is String) {
      throw AppFailure(json['code'] as String, json['message'] as String, json['action'] as String? ?? '', traceId: json['traceId'] as String?);
    }
    throw AppFailure.unexpected;
  }

  Future<Map<String, dynamic>> _map(String path, {String? token, Map<String, Object?>? body}) async {
    final json = await _request(path, token: token, body: body);
    if (json is! Map<String, dynamic>) throw AppFailure.unexpected;
    return json;
  }

  @override
  Future<String> minVersion() async => (await _map('/staff-app/version'))['minVersion'] as String? ?? '0.0.0';

  @override
  Future<AppRelease?> latestRelease() async {
    try {
      final json = await _map('/app-equipe/versao');
      final version = json['version'];
      final size = json['size'];
      final sha256 = json['sha256'];
      if (version is! String || size is! num || sha256 is! String) return null;
      return (version: version, size: size.toInt(), sha256: sha256);
    } on AppFailure catch (failure) {
      // Nenhuma versão liberada ainda.
      if (failure.code == 'FA560') return null;
      rethrow;
    }
  }

  @override
  Future<({String token, bool mustChangePassword})> login(String email, String password) async {
    // "client" diz à central que a sessão é a do celular (30 dias sem uso).
    final json = await _map('/auth/login', body: {'email': email, 'password': password, 'client': 'staff-app'});
    final token = json['token'];
    if (token is! String || token.isEmpty) throw AppFailure.unexpected;
    return (token: token, mustChangePassword: json['mustChangePassword'] == true);
  }

  @override
  Future<({String token, bool mustChangePassword})> linkLogin(String code) async {
    final json = await _map('/staff-app/link/redeem', body: {'code': code});
    final token = json['token'];
    if (token is! String || token.isEmpty) throw AppFailure.unexpected;
    return (token: token, mustChangePassword: json['mustChangePassword'] == true);
  }

  @override
  Future<void> logout(String token) => _request('/auth/logout', token: token, body: const {});

  @override
  Future<StaffUser> me(String token) async => StaffUser.fromJson(await _map('/auth/me', token: token));

  @override
  Future<void> changePassword(String token, String currentPassword, String newPassword) =>
      _request('/auth/change-password', token: token, body: {'currentPassword': currentPassword, 'newPassword': newPassword});

  @override
  Future<Map<String, dynamic>> revenueGoals(String token, String month) => _map('/admin/dashboard/goals?month=$month', token: token);

  @override
  Future<Map<String, dynamic>> targets(String token, String month) => _map('/admin/sales-targets?month=$month', token: token);

  @override
  Future<Map<String, dynamic>> commissions(String token, String from, String to) =>
      _map('/admin/commissions?from=$from&to=$to', token: token);

  @override
  Future<Map<String, dynamic>> commissionStatement(String token, String sellerId, String from, String to) =>
      _map('/admin/commissions/${Uri.encodeComponent(sellerId)}?from=$from&to=$to', token: token);

  @override
  Future<Map<String, dynamic>> releaseRequests(String token) => _map('/admin/release-requests', token: token);

  @override
  Future<List<Map<String, dynamic>>> standardReasons(String token) async {
    final json = await _request('/admin/standard-reasons/options', token: token);
    if (json is! List) throw AppFailure.unexpected;
    return json.whereType<Map<String, dynamic>>().toList();
  }

  @override
  Future<void> answerRelease(String token, String id, {required bool approve, String? reason, String? password, String? deviceId, String? deviceKey}) =>
      _request('/admin/release-requests/${Uri.encodeComponent(id)}/answer', token: token, body: {
        'approve': approve,
        'reason': ?reason,
        'password': ?password,
        'deviceId': ?deviceId,
        'deviceKey': ?deviceKey,
      });

  @override
  Future<void> registerDevice(String token, {required String id, required String name, required String key, required String password}) =>
      _request('/staff-app/devices', token: token, body: {'id': id, 'name': name, 'key': key, 'password': password});

  @override
  Future<void> revokeDevice(String token, String id) => _request('/staff-app/devices/${Uri.encodeComponent(id)}/revoke', token: token, body: const {});

  @override
  Future<Map<String, dynamic>> registerAttendance(String token, {required String id, required Fix fix}) => _map(
    '/staff-app/attendance',
    token: token,
    body: {'id': id, 'latitude': fix.latitude, 'longitude': fix.longitude, 'accuracy': fix.accuracy, 'mocked': fix.mocked},
  );

  @override
  Future<Map<String, dynamic>> myAttendance(String token) => _map('/staff-app/attendance', token: token);

  @override
  Future<Map<String, dynamic>> goodsReceiptHome(String token) => _map('/staff-app/goods-receipts', token: token);

  @override
  Future<Map<String, dynamic>> checkReceiptKey(String token, {required String branchId, required String accessKey}) =>
      _map('/staff-app/goods-receipts/check', token: token, body: {'branchId': branchId, 'accessKey': accessKey});

  @override
  Future<Map<String, dynamic>> registerGoodsReceipt(
    String token, {
    required String id,
    required String branchId,
    required List<String> accessKeys,
    required int volumes,
  }) => _map('/staff-app/goods-receipts', token: token, body: {'id': id, 'branchId': branchId, 'accessKeys': accessKeys, 'volumes': volumes});

  @override
  Future<Map<String, dynamic>> sampleCounts(String token) => _map('/staff-app/sample-counts', token: token);

  @override
  Future<Map<String, dynamic>> setSampleCountItem(String token, {required String itemId, required num quantity}) =>
      _map('/staff-app/sample-counts/items/$itemId', token: token, body: {'quantity': quantity});

  @override
  Future<void> registerPushDevice(String token, String address) => _request('/staff-app/push-device', token: token, body: {'token': address});

  @override
  Future<void> recordScreen(String token, String screen) => _request('/screen-usage', token: token, body: {'app': 'staff', 'screen': screen});

  @override
  Future<void> unregisterPushDevice(String token) => _request('/staff-app/push-device/remove', token: token, body: const {});

  @override
  Future<Map<String, dynamic>?> supportCall(String token) async {
    final call = (await _map('/staff-app/support/call', token: token))['call'];
    return call is Map<String, dynamic> ? call : null;
  }

  @override
  Future<Map<String, dynamic>> startSupportCall(String token, {required String id, required String kind}) =>
      _map('/staff-app/support/calls', token: token, body: {'id': id, 'kind': kind});

  @override
  Future<Map<String, dynamic>> supportCallState(String token, String id, {required int after}) =>
      _map('/staff-app/support/calls/$id?after=$after', token: token);

  @override
  Future<Map<String, dynamic>> answerSupportCall(String token, String id, {required bool accept}) =>
      _map('/staff-app/support/calls/$id/answer', token: token, body: {'accept': accept});

  @override
  Future<void> sendSupportCallSignal(String token, String id, {required String kind, required String payload}) =>
      _request('/staff-app/support/calls/$id/signals', token: token, body: {'kind': kind, 'payload': payload});

  @override
  Future<void> endSupportCall(String token, String id) => _request('/staff-app/support/calls/$id/end', token: token, body: const {});

  @override
  Future<int> supportUnread(String token) async => ((await _map('/staff-app/support/unread', token: token))['unread'] as num?)?.toInt() ?? 0;

  @override
  Future<Map<String, dynamic>> supportChat(String token, {int? after, required bool read}) =>
      _map('/staff-app/support?read=${read ? 1 : 0}${after == null ? '' : '&after=$after'}', token: token);

  @override
  Future<Map<String, dynamic>> sendSupportText(String token, {required String id, required String body}) =>
      _map('/staff-app/support/messages', token: token, body: {'id': id, 'body': body});

  @override
  Future<Map<String, dynamic>> sendSupportFile(String token, {required String id, required MediaFile file}) async {
    final source = File(file.path);
    final int size;
    try {
      size = await source.length();
    } catch (_) {
      throw AppFailure.unexpected;
    }
    // Conferido antes de gastar a internet da pessoa; a central confere de novo.
    if (size > supportFileLimit(file.kind) || (file.durationSeconds ?? 0) > supportAudioLimitSeconds) throw AppFailure.supportFileTooLarge;
    final duration = file.durationSeconds;
    return _upload(
      Uri.parse('$baseUrl/staff-app/support/messages/${Uri.encodeComponent(id)}/file?kind=${file.kind}${duration == null ? '' : '&duration=$duration'}'),
      token,
      source,
      file.mime,
      size,
    );
  }

  /// Envia o arquivo como corpo do pedido, aos poucos (sem carregar inteiro na memória).
  Future<Map<String, dynamic>> _upload(Uri uri, String token, File source, String mime, int size) async {
    final request = http.StreamedRequest('PUT', uri)
      ..headers['Authorization'] = 'Bearer $token'
      ..headers['Content-Type'] = mime
      ..contentLength = size;
    final http.Response response;
    try {
      // Vídeo em rede lenta demora: o prazo é o do envio, não o das consultas.
      unawaited(source.openRead().pipe(request.sink).catchError((Object _) => request.sink.close()));
      response = await http.Response.fromStream(await _client.send(request)).timeout(uploadTimeout);
    } catch (_) {
      throw AppFailure.unavailable;
    }
    final json = _decode(response);
    if (json is! Map<String, dynamic>) throw AppFailure.unexpected;
    return json;
  }

  @override
  Future<Map<String, dynamic>> mySchedule(String token) => _map('/schedule/mine?days=28', token: token);

  @override
  Future<Map<String, dynamic>> mySalesAlerts(String token) => _map('/sales-alerts/mine', token: token);

  @override
  Future<Map<String, dynamic>> myTasks(String token) => _map('/tasks/mine', token: token);

  @override
  Future<Map<String, dynamic>> taskRanking(String token, String? month) => _map('/tasks/ranking${month == null ? '' : '?month=$month'}', token: token);

  @override
  Future<Map<String, dynamic>> startTask(String token, String id) => _map('/tasks/${Uri.encodeComponent(id)}/start', token: token, body: const {});

  @override
  Future<Map<String, dynamic>> saveTask(String token, String id, {required Map<String, Object?> answers, String? note, required bool finish}) =>
      _map('/tasks/${Uri.encodeComponent(id)}/${finish ? 'finish' : 'save'}', token: token, body: {'answers': answers, 'note': note});

  @override
  Future<String> sendTaskFile(String token, String taskId, MediaFile file) async {
    final kind = taskFileKind(file);
    final source = File(file.path);
    final int size;
    try {
      size = await source.length();
    } catch (_) {
      throw AppFailure.unexpected;
    }
    // Conferido antes de gastar a internet da pessoa; a central confere de novo.
    if (!taskAccepts(file) || size < 1 || size > taskFileLimit(kind)) throw AppFailure.taskFileInvalid;
    final json = await _upload(Uri.parse('$baseUrl/tasks/${Uri.encodeComponent(taskId)}/files?kind=$kind'), token, source, file.mime, size);
    final id = json['id'];
    if (id is! String) throw AppFailure.unexpected;
    return id;
  }

  @override
  Future<void> removeTaskFile(String token, String fileId) => _request('/tasks/files/${Uri.encodeComponent(fileId)}/remove', token: token, body: const {});

  @override
  SupportAttachment taskAttachment(String token, {required String fileId, required String kind}) => SupportAttachment(
    kind: kind == 'photo' ? 'image' : kind,
    uri: Uri.parse('$baseUrl/tasks/files/${Uri.encodeComponent(fileId)}'),
    headers: {'Authorization': 'Bearer $token'},
  );

  @override
  SupportAttachment supportAttachment(String token, {required String messageId, required String kind, int? durationSeconds}) => SupportAttachment(
    kind: kind,
    uri: Uri.parse('$baseUrl/staff-app/support/messages/${Uri.encodeComponent(messageId)}/file'),
    headers: {'Authorization': 'Bearer $token'},
    durationSeconds: durationSeconds,
  );
}
