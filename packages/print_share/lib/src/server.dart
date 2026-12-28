import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'protocol.dart';
import 'queue.dart';

/// Identidade do Suri Impressão na central: o caixa leva só o resumo da chave, que não serve para mais nada.
class PrintServerIdentity {
  const PrintServerIdentity({required this.id, required this.tokenHash, required this.name, required this.version});

  final String id;

  /// SHA-256 da chave, em base64url.
  final String tokenHash;
  final String name;
  final String version;
}

/// O que o servidor precisa do Suri Impressão: impressoras, chaves dos PDVs e a impressão em si.
abstract class PrintShareHost {
  /// Nome do computador mostrado ao PDV.
  String get name;

  /// Versão do app.
  String get version;

  /// Código de pareamento mostrado na tela agora.
  String get pairingCode;

  /// Impressoras compartilhadas.
  List<SharedPrinter> get printers;

  /// Segredo do PDV pareado com este id, ou null.
  String? secretOf(String keyId);

  /// Um PDV pareado vai apresentar este computador à central. Null: sem central configurada.
  Future<({String id, String tokenHash})?> introduce();

  /// Guarda o PDV que acabou de parear.
  Future<void> addKey(PrintKey key, String terminalName);

  /// Manda o trabalho à impressora. Falha com [PrintFailure] para o PDV saber o motivo. Devolve o
  /// trabalho para o PDV acompanhar na fila, quando dá (a bobina; o PDF sai por outro programa).
  Future<QueueJob?> print(SharedPrinter printer, JobType type, Uint8List data, String keyId);
}

/// Impressão recusada pela impressora ou pelo Windows (sem papel, fila parada, desligada).
class PrintFailure implements Exception {
  const PrintFailure(this.reason);

  final String reason;

  @override
  String toString() => 'PrintFailure: $reason';
}

class _Pairing {
  _Pairing(this.keyPair, this.clientPublic, this.serverPublic, this.expires);

  final SimpleKeyPair keyPair;
  final List<int> clientPublic;
  final List<int> serverPublic;
  final DateTime expires;
}

/// Trabalho que um PDV pode acompanhar e tirar da fila: só o próprio PDV que mandou.
class _Tracked {
  const _Tracked(this.keyId, this.job, this.at);

  final String keyId;
  final QueueJob job;
  final DateTime at;
}

class _Reply {
  const _Reply(this.status, this.body);

  final int status;
  final Map<String, Object?> body;
}

/// Servidor HTTP do Suri Impressão na rede da loja. Só o pareamento e as informações básicas são
/// abertos; listar impressoras e imprimir exigem a assinatura de um PDV pareado.
class PrintShareServer {
  PrintShareServer(this.host, {DateTime Function()? clock, this.maxWrongCodes = 5, this.lockTime = const Duration(minutes: 5)})
    : _clock = clock ?? DateTime.now;

  final PrintShareHost host;
  final DateTime Function() _clock;

  /// Códigos errados seguidos antes de travar o pareamento.
  final int maxWrongCodes;
  final Duration lockTime;

  HttpServer? _server;
  final _pairings = <String, _Pairing>{};
  final _seen = <String, DateTime>{};
  final _jobs = <String, _Tracked>{};

  /// Tempo em que o PDV ainda pode perguntar por um trabalho, e quantos ficam guardados.
  static const _jobLife = Duration(hours: 12);
  static const _maxJobs = 500;
  var _wrongCodes = 0;
  DateTime? _lockedUntil;

  int? get port => _server?.port;

  Future<void> start({int port = printSharePort, InternetAddress? address}) async {
    final server = await HttpServer.bind(address ?? InternetAddress.anyIPv4, port);
    _server = server;
    server.listen((request) => unawaited(_handle(request)));
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  /// Código novo na tela: libera o pareamento travado.
  void resetLock() {
    _wrongCodes = 0;
    _lockedUntil = null;
  }

  Future<void> _handle(HttpRequest request) async {
    _Reply reply;
    try {
      reply = await _route(request);
    } on FormatException {
      reply = const _Reply(422, {'error': 'invalid'});
    } on _TooLarge {
      reply = const _Reply(413, {'error': 'too_large'});
    } on PrintFailure catch (failure) {
      reply = _Reply(502, {'error': 'print_failed', 'reason': failure.reason});
    } catch (_) {
      reply = const _Reply(500, {'error': 'internal'});
    }
    try {
      request.response
        ..statusCode = reply.status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(reply.body));
      await request.response.close();
    } catch (_) {
      // O PDV desistiu da conexão: nada a fazer.
    }
  }

  Future<_Reply> _route(HttpRequest request) async {
    final path = request.uri.path;
    final method = request.method;
    if (method == 'GET' && path == '/v1/info') {
      await request.drain<void>();
      return _Reply(200, {'protocol': printShareProtocol, 'name': host.name, 'version': host.version});
    }
    if (method == 'POST' && path == '/v1/pair/start') return _pairStart(await _json(request));
    if (method == 'POST' && path == '/v1/pair/finish') return _pairFinish(await _json(request));

    final body = await _body(request, maxJobBytes);
    final keyId = await _verify(request, body);
    if (keyId == null) return const _Reply(401, {'error': 'unauthorized'});

    if (method == 'GET' && path == '/v1/printers') {
      return _Reply(200, {'printers': [for (final printer in host.printers) printer.toJson()]});
    }
    if (method == 'GET' && path == '/v1/prove') {
      final nonce = request.uri.queryParameters['nonce'] ?? '';
      final called = request.uri.queryParameters['host'] ?? '';
      if (nonce.length < 16 || nonce.length > 64) throw const FormatException('nonce');
      // Só responde por um endereço deste computador.
      final secret = host.secretOf(keyId);
      if (secret == null || !await _isOwn(called)) return const _Reply(404, {'error': 'not_found'});
      return _Reply(200, {'proof': await serverProof(secret, keyId, nonce, called)});
    }
    if (method == 'GET' && path == '/v1/identity') {
      final identity = await host.introduce();
      if (identity == null) return const _Reply(404, {'error': 'not_found'});
      return _Reply(200, {'id': identity.id, 'token_hash': identity.tokenHash, 'name': host.name, 'version': host.version});
    }
    if (method == 'POST' && path == '/v1/print') {
      final type = JobType.parse(request.uri.queryParameters['type']);
      final printerId = request.uri.queryParameters['printer'];
      final printer = host.printers.where((item) => item.id == printerId).firstOrNull;
      if (printer == null) return const _Reply(404, {'error': 'printer_missing'});
      if (printer.kind != type.printerKind) return const _Reply(422, {'error': 'wrong_kind'});
      if (body.isEmpty) throw const FormatException('trabalho vazio');
      final job = await host.print(printer, type, body, keyId);
      return _Reply(200, {'printed': true, if (job != null) 'job': _track(keyId, job)});
    }
    if (path == '/v1/job' || path == '/v1/job/cancel') {
      final tracked = _jobs[request.uri.queryParameters['job']];
      if (tracked == null || tracked.keyId != keyId) return const _Reply(404, {'error': 'job_missing'});
      if (method == 'GET' && path == '/v1/job') {
        final reading = await tracked.job.read();
        return _Reply(200, {'state': reading.state.name, 'reason': reading.reason?.name});
      }
      if (method == 'POST' && path == '/v1/job/cancel') return _Reply(200, {'canceled': await tracked.job.cancel()});
    }
    return const _Reply(404, {'error': 'not_found'});
  }

  static Future<bool> _isOwn(String address) async {
    final parsed = InternetAddress.tryParse(address);
    if (parsed == null) return false;
    if (parsed.isLoopback) return true;
    final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
    return interfaces.any((interface) => interface.addresses.any((own) => own.address == parsed.address));
  }

  String _track(String keyId, QueueJob job) {
    final now = _clock();
    _jobs.removeWhere((_, tracked) => now.difference(tracked.at) > _jobLife);
    while (_jobs.length >= _maxJobs) {
      _jobs.remove(_jobs.keys.first);
    }
    final token = randomToken(12);
    _jobs[token] = _Tracked(keyId, job, now);
    return token;
  }

  // ---- Pareamento ----

  bool get _locked {
    final until = _lockedUntil;
    if (until == null) return false;
    if (_clock().isAfter(until)) {
      resetLock();
      return false;
    }
    return true;
  }

  Future<_Reply> _pairStart(Map<String, dynamic> data) async {
    if (_locked) return const _Reply(429, {'error': 'locked'});
    final clientPublic = decodeToken(data['public'] as String);
    if (clientPublic.length != 32) throw const FormatException('chave');
    final now = _clock();
    _pairings.removeWhere((_, pairing) => now.isAfter(pairing.expires));
    if (_pairings.length >= 20) return const _Reply(429, {'error': 'busy'});
    final keyPair = await newPairingKeyPair();
    final serverPublic = (await keyPair.extractPublicKey()).bytes;
    final id = randomToken(12);
    _pairings[id] = _Pairing(keyPair, clientPublic, serverPublic, now.add(const Duration(minutes: 2)));
    return _Reply(200, {'session': id, 'public': base64UrlEncode(serverPublic).replaceAll('=', '')});
  }

  Future<_Reply> _pairFinish(Map<String, dynamic> data) async {
    if (_locked) return const _Reply(429, {'error': 'locked'});
    final id = data['session'] as String;
    final pairing = _pairings.remove(id);
    if (pairing == null || _clock().isAfter(pairing.expires)) return const _Reply(410, {'error': 'expired'});
    final name = (data['name'] as String? ?? '').trim();
    if (name.isEmpty || name.length > 60) throw const FormatException('nome');
    final key = await pairingKey(pairing.keyPair, pairing.clientPublic, pairing.clientPublic, pairing.serverPublic, id);
    final expected = await pairingProof(key, host.pairingCode, id);
    if (!sameText(expected, data['proof'] as String? ?? '')) {
      _wrongCodes += 1;
      if (_wrongCodes >= maxWrongCodes) _lockedUntil = _clock().add(lockTime);
      return const _Reply(403, {'error': 'wrong_code'});
    }
    _wrongCodes = 0;
    final printKey = PrintKey(id: randomToken(12), secret: randomToken(32));
    await host.addKey(printKey, name);
    return _Reply(200, {'key': printKey.id, 'secret': await sealSecret(key, printKey.secret)});
  }

  // ---- Assinatura ----

  /// Id do PDV que assinou o pedido, ou null (desconhecido, assinatura errada, hora fora ou repetido).
  Future<String?> _verify(HttpRequest request, Uint8List body) async {
    final keyId = request.headers.value('x-suri-key');
    final time = int.tryParse(request.headers.value('x-suri-time') ?? '');
    final sign = request.headers.value('x-suri-sign');
    if (keyId == null || time == null || sign == null) return null;
    final secret = host.secretOf(keyId);
    if (secret == null) return null;
    final now = _clock();
    if ((now.millisecondsSinceEpoch - time).abs() > maxClockSkew.inMilliseconds) return null;
    final expected = await signRequest(secret, request.method, request.uri.toString(), time, await sha256Hex(body));
    if (!sameText(expected, sign)) return null;
    _seen.removeWhere((_, at) => now.difference(at) > maxClockSkew * 2);
    if (_seen.containsKey(sign)) return null;
    _seen[sign] = now;
    return keyId;
  }

  static Future<Map<String, dynamic>> _json(HttpRequest request) async {
    final body = await _body(request, 4096);
    final data = jsonDecode(utf8.decode(body));
    if (data is! Map<String, dynamic>) throw const FormatException('corpo');
    return data;
  }

  static Future<Uint8List> _body(HttpRequest request, int limit) async {
    if (request.contentLength > limit) throw const _TooLarge();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
      if (builder.length > limit) throw const _TooLarge();
    }
    return builder.takeBytes();
  }
}

class _TooLarge implements Exception {
  const _TooLarge();
}
