import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'protocol.dart';
import 'queue.dart';
import 'server.dart' show PrintServerIdentity;

/// Por que a conversa com o Suri Impressão falhou. O PDV transforma em mensagem com código.
enum PrintShareError {
  /// Não respondeu: computador desligado, app fechado, endereço errado ou firewall.
  offline,

  /// Código de pareamento errado.
  wrongCode,

  /// Muitos códigos errados: o pareamento está travado por alguns minutos.
  locked,

  /// O PDV não está mais pareado (foi removido no Suri Impressão).
  unauthorized,

  /// A impressora escolhida não é mais compartilhada.
  printerMissing,

  /// Trabalho maior que o aceito.
  tooLarge,

  /// A impressora ou o Windows recusou (sem papel, fila parada, desligada).
  printFailed,

  /// Resposta que este PDV não entende (versão diferente).
  protocol,
}

class PrintShareException implements Exception {
  const PrintShareException(this.error, [this.detail, this.sent = true]);

  final PrintShareError error;
  final String? detail;

  /// O pedido pode ter chegado ao servidor. Falso só quando nem conectou: aí mandar de novo, em outro
  /// endereço, não repete a impressão.
  final bool sent;

  @override
  String toString() => 'PrintShareException: ${error.name}${detail == null ? '' : ' ($detail)'}';
}

/// Lado do PDV: pareia, lista as impressoras e manda os trabalhos.
class PrintShareClient {
  PrintShareClient({required this.host, this.port = printSharePort, this.key, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final String host;
  final int port;

  /// Chave do pareamento (vazia: ainda não pareado).
  PrintKey? key;
  final DateTime Function() _clock;

  static const _connectTimeout = Duration(seconds: 3);
  static const _timeout = Duration(seconds: 60);

  Future<({String name, String version})> info() async {
    final data = await _send('GET', '/v1/info');
    if (data['protocol'] != printShareProtocol) throw const PrintShareException(PrintShareError.protocol);
    return (name: data['name'] as String, version: data['version'] as String);
  }

  /// Pareia com o código mostrado no Suri Impressão e guarda a chave em [key].
  Future<PrintKey> pair(String code, String terminalName) async {
    final keyPair = await newPairingKeyPair();
    final clientPublic = (await keyPair.extractPublicKey()).bytes;
    final start = await _send('POST', '/v1/pair/start', json: {'public': base64UrlEncode(clientPublic).replaceAll('=', '')});
    final session = start['session'] as String;
    final serverPublic = decodeToken(start['public'] as String);
    final shared = await pairingKey(keyPair, serverPublic, clientPublic, serverPublic, session);
    final done = await _send('POST', '/v1/pair/finish', json: {
      'session': session,
      'name': terminalName,
      'proof': await pairingProof(shared, code.trim(), session),
    });
    final paired = PrintKey(id: done['key'] as String, secret: await openSecret(shared, done['secret'] as String));
    key = paired;
    return paired;
  }

  /// Este endereço é o computador pareado? Ele prova que tem o segredo do pareamento. Falso também para o
  /// Suri Impressão de versão antiga, que não sabe provar.
  Future<bool> proves() async {
    final current = key;
    if (current == null) return false;
    final nonce = randomToken(16);
    try {
      final data = await _send('GET', '/v1/prove?${Uri(queryParameters: {'nonce': nonce, 'host': host}).query}', signed: true);
      return sameText(await serverProof(current.secret, current.id, nonce, host), data['proof'] as String? ?? '');
    } on PrintShareException catch (error) {
      if (error.error == PrintShareError.offline) rethrow;
      return false;
    }
  }

  Future<List<SharedPrinter>> printers() async {
    final data = await _send('GET', '/v1/printers', signed: true);
    return [for (final item in data['printers'] as List) SharedPrinter.fromJson((item as Map).cast<String, dynamic>())];
  }

  /// Identidade para apresentar à central; null quando o Suri Impressão é de versão antiga.
  Future<PrintServerIdentity?> identity() async {
    final Map<String, dynamic> data;
    try {
      data = await _send('GET', '/v1/identity', signed: true);
    } on PrintShareException catch (error) {
      if (error.error == PrintShareError.protocol) return null;
      rethrow;
    }
    return PrintServerIdentity(
      id: data['id'] as String,
      tokenHash: data['token_hash'] as String,
      name: data['name'] as String,
      version: data['version'] as String,
    );
  }

  /// Devolve o trabalho para acompanhar na fila; null quando o Suri Impressão é de versão antiga.
  Future<QueueJob?> printEscPos(String printerId, Uint8List data) async {
    final token = (await _print(printerId, JobType.escpos, data))['job'];
    return token is String ? _RemoteJob(this, token) : null;
  }

  Future<void> printPdf(String printerId, Uint8List data) => _print(printerId, JobType.pdf, data);

  Future<Map<String, dynamic>> _print(String printerId, JobType type, Uint8List data) async {
    if (data.length > maxJobBytes) throw const PrintShareException(PrintShareError.tooLarge);
    final query = Uri(queryParameters: {'printer': printerId, 'type': type.name}).query;
    return _send('POST', '/v1/print?$query', bytes: data, signed: true);
  }

  Future<Map<String, dynamic>> _send(String method, String target, {Map<String, Object?>? json, Uint8List? bytes, bool signed = false}) async {
    final body = bytes ?? (json == null ? Uint8List(0) : Uint8List.fromList(utf8.encode(jsonEncode(json))));
    final client = HttpClient()..connectionTimeout = _connectTimeout;
    var sent = false;
    try {
      final request = await client.openUrl(method, Uri.parse('http://$host:$port$target')).timeout(_timeout);
      sent = true;
      request.headers.contentType = json != null ? ContentType.json : ContentType.binary;
      request.contentLength = body.length;
      if (signed) {
        final current = key;
        if (current == null) throw const PrintShareException(PrintShareError.unauthorized);
        final time = _clock().millisecondsSinceEpoch;
        request.headers
          ..set('x-suri-key', current.id)
          ..set('x-suri-time', '$time')
          ..set('x-suri-sign', await signRequest(current.secret, method, target, time, await sha256Hex(body)));
      }
      request.add(body);
      final response = await request.close().timeout(_timeout);
      final text = await utf8.decodeStream(response).timeout(_timeout);
      final Map<String, dynamic> data;
      try {
        data = (jsonDecode(text) as Map).cast<String, dynamic>();
      } catch (_) {
        throw const PrintShareException(PrintShareError.protocol);
      }
      if (response.statusCode == 200) return data;
      throw PrintShareException(switch (data['error']) {
        'wrong_code' || 'expired' => PrintShareError.wrongCode,
        'locked' || 'busy' => PrintShareError.locked,
        'unauthorized' => PrintShareError.unauthorized,
        'printer_missing' || 'wrong_kind' => PrintShareError.printerMissing,
        'too_large' => PrintShareError.tooLarge,
        'print_failed' => PrintShareError.printFailed,
        _ => PrintShareError.protocol,
      }, data['reason'] as String?);
    } on SocketException {
      throw PrintShareException(PrintShareError.offline, null, sent);
    } on HttpException {
      throw PrintShareException(PrintShareError.offline, null, sent);
    } on TimeoutException {
      throw PrintShareException(PrintShareError.offline, null, sent);
    } finally {
      client.close(force: true);
    }
  }
}

/// Trabalho na fila do Suri Impressão. Falha de rede não é erro do comprovante, que já foi aceito: só
/// fica sem confirmação.
class _RemoteJob implements QueueJob {
  const _RemoteJob(this._client, this._token);

  final PrintShareClient _client;
  final String _token;

  String get _query => Uri(queryParameters: {'job': _token}).query;

  @override
  Future<QueueReading> read() async {
    try {
      final data = await _client._send('GET', '/v1/job?$_query', signed: true);
      return QueueReading(QueueState.parse(data['state']), QueueReason.parse(data['reason']));
    } on PrintShareException {
      return const QueueReading(QueueState.unknown);
    }
  }

  @override
  Future<bool> cancel() async {
    try {
      return (await _client._send('POST', '/v1/job/cancel?$_query', signed: true))['canceled'] == true;
    } on PrintShareException {
      return false;
    }
  }
}
