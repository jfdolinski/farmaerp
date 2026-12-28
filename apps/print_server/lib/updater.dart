import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

/// Chaves públicas que assinam as versões (cópia de scripts/release/update-keys.json, conferida por
/// teste). Só instala o arquivo assinado por uma delas.
const updatePublicKeys = <String>['Ysd70sEK+5+9mtWwd4Iv7Q8o7NEl+sR6sds2ijlsg1U='];

/// [next] é mais nova que [current] (números separados por ponto)?
bool isNewer(String next, String current) {
  List<int>? parts(String text) => RegExp(r'^\d+(\.\d+)*$').hasMatch(text) ? text.split('.').map(int.parse).toList() : null;
  final a = parts(next);
  final b = parts(current);
  if (a == null || b == null) return false;
  for (var i = 0; i < a.length || i < b.length; i++) {
    final x = i < a.length ? a[i] : 0;
    final y = i < b.length ? b[i] : 0;
    if (x != y) return x > y;
  }
  return false;
}

/// Confere a assinatura Ed25519 da versão, no mesmo formato do PDV e de scripts/release/release-format.mjs.
Future<bool> verifyRelease({
  required String version,
  required String sha256,
  required int size,
  required String signature,
  List<String> keys = updatePublicKeys,
}) async {
  final message = utf8.encode('farmaerp-release-v1\nprint_server\nwindows\n$version\n$sha256\n$size');
  final List<int> bytes;
  try {
    bytes = base64.decode(signature);
  } on FormatException {
    return false;
  }
  if (bytes.length != 64) return false;
  for (final key in keys) {
    final raw = base64.decode(key);
    final ok = await Ed25519().verify(message, signature: Signature(bytes, publicKey: SimplePublicKey(raw, type: KeyPairType.ed25519)));
    if (ok) return true;
  }
  return false;
}

/// Atualização do Suri Impressão: confere a versão liberada de tempos em tempos, baixa em segundo
/// plano e só instala o arquivo com o tamanho, o resumo e a assinatura certos. Instala sozinha quando o
/// app é aberto ([opened]) ou de madrugada, sem impressão nos últimos minutos (um PDV que imprimir no
/// meio cai no PDF de reserva); o botão da tela fica para instalar antes disso. Falha de internet só adia.
class AppUpdater extends ChangeNotifier {
  AppUpdater({
    required this.apiUrl,
    required this.currentVersion,
    required this.directory,
    required this.lastJobAt,
    this.client = HttpClient.new,
    this.run = _runInstaller,
    this.keys = updatePublicKeys,
    this.windowVisible,
    DateTime Function()? clock,
    @visibleForTesting this.allowHttp = false,
  }) : _clock = clock ?? DateTime.now;

  /// Só nos testes, com o servidor na própria máquina.
  final bool allowHttp;

  static const _maxBytes = 300 * 1024 * 1024;

  final String apiUrl;
  final String currentVersion;
  final Directory directory;

  /// Último trabalho recebido (vazio: nenhum desde que abriu).
  final DateTime? Function() lastJobAt;
  final HttpClient Function() client;

  /// Abre o instalador em modo silencioso (ele fecha este app e o reabre no fim).
  final Future<void> Function(String path) run;
  final List<String> keys;

  /// A janela está aberta? Depois de instalar, ela volta como estava.
  final Future<bool> Function()? windowVisible;
  final DateTime Function() _clock;

  /// Versão baixada e conferida, pronta para instalar.
  String? ready;
  bool installing = false;
  String? _path;
  bool _checking = false;
  Timer? _timer;
  Timer? _openTimer;

  /// Até quando a abertura do app ainda instala sozinha (internet lenta, impressão em andamento).
  DateTime? _openUntil;

  /// Versão que já se tentou instalar sem dar certo: ao abrir, não tenta de novo, para não ficar
  /// reiniciando; o botão e a madrugada continuam valendo.
  String? _failed;

  File get _attempt => File('${directory.path}${Platform.pathSeparator}tentativa.json');

  /// Lê a última instalação, na abertura do app. Devolve se a janela estava aberta antes de atualizar.
  Future<bool> resume() async {
    try {
      final data = jsonDecode(await _attempt.readAsString()) as Map<String, dynamic>;
      final version = data['version'] as String;
      if (isNewer(version, currentVersion)) {
        _failed = version;
        return false;
      }
      await _attempt.delete();
      return data['window'] == true;
    } catch (_) {
      // Sem tentativa guardada, ou arquivo estragado.
      return false;
    }
  }

  /// O app foi aberto (ou a janela, pelo ícone): procura a versão nova e já instala.
  Future<void> opened() async {
    _openUntil = _clock().add(const Duration(minutes: 30));
    await check();
    await applyIfOpened();
  }

  /// Instala a versão pronta logo depois da abertura, sem impressão no último minuto.
  Future<void> applyIfOpened() async {
    final until = _openUntil;
    if (until == null || _path == null || ready == _failed) return;
    final now = _clock();
    if (now.isAfter(until)) {
      _openUntil = null;
      return;
    }
    final last = lastJobAt();
    if (last != null && now.difference(last) < const Duration(minutes: 1)) return;
    await apply();
  }

  /// Confere ao abrir e a cada 6 horas, e tenta instalar de madrugada a cada 10 minutos.
  void start() {
    unawaited(opened());
    _openTimer = Timer.periodic(const Duration(seconds: 20), (_) => unawaited(applyIfOpened()));
    var ticks = 0;
    _timer = Timer.periodic(const Duration(minutes: 10), (_) {
      ticks += 1;
      // Sem internet na abertura (o computador acabou de ligar), tenta de novo logo.
      final opening = _openUntil != null && _clock().isBefore(_openUntil!);
      if (ticks % 36 == 0 || (opening && _path == null)) unawaited(check());
      unawaited(applyIfQuiet());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _openTimer?.cancel();
    super.dispose();
  }

  Uri get _base => Uri.parse('${apiUrl.replaceFirst(RegExp(r'/+$'), '')}/suri-impressao');

  Future<void> check() async {
    final base = Uri.tryParse(apiUrl);
    // Só endereço protegido: pela rede comum, alguém poderia trocar a resposta.
    if (_checking || installing || base == null || (base.scheme != 'https' && !allowHttp)) return;
    _checking = true;
    final http = client()..connectionTimeout = const Duration(seconds: 15);
    try {
      await _download(http);
    } catch (_) {
      // Sem internet ou arquivo incompleto: fica para a próxima vez.
    } finally {
      http.close(force: true);
      _checking = false;
    }
  }

  Future<HttpClientResponse> _get(HttpClient http, Uri url) async {
    final request = await http.getUrl(url);
    request.followRedirects = false;
    final response = await request.close().timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) throw const HttpException('resposta');
    return response;
  }

  Future<void> _download(HttpClient http) async {
    final info = await _get(http, _base.replace(path: '${_base.path}/versao'));
    final json = jsonDecode(await utf8.decodeStream(info.timeout(const Duration(seconds: 30)))) as Map<String, dynamic>;
    final version = json['version'] as String;
    final size = json['size'] as int;
    final sha256 = json['sha256'] as String;
    final signature = json['signature'] as String? ?? '';
    if (size < 1 || size > _maxBytes || version == ready || !isNewer(version, currentVersion)) return;
    // Assinatura antes de baixar: versão que não veio do Suri nem é baixada.
    if (!await verifyRelease(version: version, sha256: sha256, size: size, signature: signature, keys: keys)) return;
    await directory.create(recursive: true);
    final file = File('${directory.path}${Platform.pathSeparator}Suri-Impressao-Setup-$version.exe');
    Future<bool> good(File file) async =>
        await file.exists() && await file.length() == size && (await Sha256().hash(await file.readAsBytes())).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join() == sha256;
    if (!await good(file)) {
      final part = File('${file.path}.part');
      final response = await _get(http, _base);
      var received = 0;
      final sink = part.openWrite();
      try {
        await sink.addStream(response.timeout(const Duration(seconds: 60)).map((chunk) {
          received += chunk.length;
          if (received > size) throw const HttpException('arquivo maior');
          return chunk;
        }));
      } finally {
        await sink.close();
      }
      if (!await good(part)) {
        await part.delete();
        return;
      }
      await part.rename(file.path);
    }
    // Sobras de versões anteriores saem da pasta.
    for (final old in directory.listSync().whereType<File>()) {
      if (old.path != file.path && old.path != _attempt.path) old.deleteSync();
    }
    _path = file.path;
    ready = version;
    notifyListeners();
  }

  /// Instala agora.
  Future<void> apply() async {
    final path = _path;
    if (path == null || installing) return;
    installing = true;
    notifyListeners();
    try {
      final window = await windowVisible?.call() ?? false;
      await _attempt.writeAsString(jsonEncode({'version': ready, 'window': window}), flush: true);
    } catch (_) {
      // Sem a anotação, só não volta com a janela aberta.
    }
    try {
      await run(path);
    } catch (_) {
      // O instalador não abriu (antivírus, arquivo tirado): segue compartilhando nesta versão.
      _failed = ready;
      installing = false;
      notifyListeners();
    }
  }

  /// De madrugada (2h às 5h) e sem impressão nos últimos 15 minutos.
  Future<void> applyIfQuiet() async {
    final now = _clock();
    final last = lastJobAt();
    if (_path == null || now.hour < 2 || now.hour >= 5) return;
    if (last != null && now.difference(last) < const Duration(minutes: 15)) return;
    await apply();
  }
}

Future<void> _runInstaller(String path) async {
  // O instalador fecha este app (CloseApplications), instala e o abre de novo, minimizado.
  await Process.start(path, ['/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-'], mode: ProcessStartMode.detached);
  exit(0);
}
