import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

/// Atualização do app, igual à do Suri Equipe: procura a versão liberada, baixa o APK, confere e pede ao
/// Android para instalar. É o único uso da internet neste app: nada da câmera passa por aqui.
abstract class AppUpdater {
  /// Baixa a versão mais nova que a instalada. Null: já está na última, ou não deu (tenta de novo depois).
  Future<ReadyUpdate?> fetch();

  /// Abre a instalação do Android, que confere a assinatura e pede a confirmação da pessoa.
  Future<void> install(ReadyUpdate update);
}

/// Versão baixada e conferida, pronta para instalar.
typedef ReadyUpdate = ({String version, String path});

/// [candidate] é mais nova que [current]. Número fora do formato nunca é.
bool isNewerVersion(String candidate, String current) {
  List<int>? parse(String value) =>
      RegExp(r'^\d{1,4}\.\d{1,4}\.\d{1,4}$').hasMatch(value) ? [for (final part in value.split('.')) int.parse(part)] : null;
  final a = parse(candidate), b = parse(current);
  if (a == null || b == null) return false;
  for (var i = 0; i < 3; i++) {
    if (a[i] != b[i]) return a[i] > b[i];
  }
  return false;
}

class AndroidUpdater implements AppUpdater {
  AndroidUpdater({required this.baseUrl, required this.version, http.Client? client}) : _client = client ?? http.Client();

  final String baseUrl;
  final String version;
  final http.Client _client;
  static const _channel = MethodChannel('suri/door_counter');

  @override
  Future<ReadyUpdate?> fetch() async {
    try {
      final answer = await _client.get(Uri.parse('$baseUrl/suri-contador/versao')).timeout(const Duration(seconds: 20));
      if (answer.statusCode != 200) return null;
      final release = jsonDecode(answer.body) as Map<String, dynamic>;
      final latest = release['version'] as String;
      if (!isNewerVersion(latest, version)) return null;
      final size = release['size'] as int, digest = release['sha256'] as String;

      final directory = Directory((await _channel.invokeMethod<String>('updateDirectory'))!);
      final target = File('${directory.path}/suri-contador-$latest.apk');
      // Já baixado e conferido antes.
      if (await target.exists() && await _matches(target, size, digest)) return (version: latest, path: target.path);
      // Sobras de versões antigas saem antes do download novo.
      await for (final entry in directory.list()) {
        if (entry is File) await entry.delete();
      }
      final response = await _client.send(http.Request('GET', Uri.parse('$baseUrl/suri-contador'))).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) return null;
      final partial = File('${target.path}.part');
      await response.stream.timeout(const Duration(seconds: 60)).pipe(partial.openWrite());
      if (!await _matches(partial, size, digest)) {
        await partial.delete();
        return null;
      }
      await partial.rename(target.path);
      return (version: latest, path: target.path);
    } catch (_) {
      // Sem internet ou download cortado: a contagem não depende disso.
      return null;
    }
  }

  /// O arquivo é o que a central publicou: mesmo tamanho e mesmo resumo (SHA-256).
  Future<bool> _matches(File file, int size, String digest) async =>
      await file.length() == size && (await sha256.bind(file.openRead()).first).toString() == digest.toLowerCase();

  @override
  Future<void> install(ReadyUpdate update) => _channel.invokeMethod<void>('installUpdate', update.path);
}
