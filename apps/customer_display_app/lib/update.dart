import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:customer_display/customer_display.dart';
import 'package:flutter/services.dart';

import 'device.dart';
import 'errors.dart';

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

/// Baixa a versão liberada em segundo plano e confere o arquivo. Quem instala é o toque em "Atualizar".
/// Falha de internet só adia: o app segue funcionando.
class AppUpdater {
  AppUpdater({
    required this.onChange,
    this.device = const DeviceApp(),
    this.client = HttpClient.new,
    this.every = const Duration(minutes: 30),
  });

  static const _maxBytes = 300 * 1024 * 1024;

  final void Function() onChange;
  final DeviceApp device;
  final HttpClient Function() client;
  final Duration every;

  /// Versão baixada e conferida, pronta para instalar.
  String? ready;
  bool installing = false;
  DisplayError? error;
  String? _path;
  DateTime? _checked;
  bool _checking = false;

  Future<void> check(String appUrl) async {
    final now = DateTime.now();
    final last = _checked;
    if (_checking || installing || appUrl.isEmpty || (last != null && now.difference(last) < every)) return;
    final url = Uri.tryParse(appUrl);
    // Só endereço protegido: pela rede comum, alguém poderia trocar a resposta.
    if (url == null || url.scheme != 'https') return;
    _checking = true;
    _checked = now;
    final http = client()..connectionTimeout = const Duration(seconds: 15);
    try {
      await _download(http, url);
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

  Future<void> _download(HttpClient http, Uri url) async {
    final info = await _get(http, url.replace(path: '${url.path}/versao'));
    final text = await utf8.decodeStream(info.timeout(const Duration(seconds: 30)));
    final json = jsonDecode(text) as Map<String, dynamic>;
    final version = json['version'] as String;
    final size = json['size'] as int;
    final sha256 = json['sha256'] as String;
    if (size < 1 || size > _maxBytes || version == ready || !isNewer(version, await device.version())) return;
    final path = '${await device.cacheDir()}/suri-cliente.apk';
    Future<bool> good(File file) async =>
        await file.exists() && await file.length() == size && await sha256Hex(file.openRead()) == sha256;
    // O arquivo já baixado serve, se for o mesmo.
    if (!await good(File(path))) {
      final part = File('$path.part');
      final response = await _get(http, url);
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
      if (installing) return;
      await part.rename(path);
    }
    _path = path;
    ready = version;
    onChange();
  }

  Future<void> install() async {
    final path = _path;
    if (path == null || installing) return;
    installing = true;
    error = null;
    onChange();
    try {
      await device.install(path);
    } on PlatformException catch (failure) {
      error = failure.code == 'permission' ? DisplayError.updatePermission : DisplayError.updateFailed;
    } catch (_) {
      error = DisplayError.updateFailed;
    }
    installing = false;
    onChange();
  }
}
