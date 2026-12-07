import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'errors.dart';

/// Versão liberada do app na central.
typedef AppRelease = ({String version, int size, String sha256});

/// Atualização do app fora da loja: baixa o APK da versão liberada, confere e pede ao Android para
/// instalar. O Android confere a assinatura (só instala por cima se for a mesma do app) e sempre
/// pede a confirmação da pessoa. Os testes trocam por um dublê.
abstract class AppUpdater {
  /// Baixa e confere o APK da versão; devolve onde ficou.
  Future<String> download(AppRelease release);

  /// Abre a instalação do Android para o arquivo baixado.
  Future<void> install(String path);
}

/// Sem atualização (fora do Android e nos testes que não tratam disso).
class NoUpdater implements AppUpdater {
  const NoUpdater();

  @override
  Future<String> download(AppRelease release) => throw AppFailure.updateDownloadFailed;

  @override
  Future<void> install(String path) => throw AppFailure.updateInstallFailed;
}

class AndroidUpdater implements AppUpdater {
  AndroidUpdater({required this.baseUrl, http.Client? client}) : _client = client ?? http.Client();

  final String baseUrl;
  final http.Client _client;
  static const _channel = MethodChannel('br.com.farmaerp.staff_app/update');

  @override
  Future<String> download(AppRelease release) async {
    try {
      final directory = Directory(await _channel.invokeMethod<String>('directory') ?? '');
      final target = File('${directory.path}/suri-equipe-${release.version}.apk');
      // Já baixado e conferido numa abertura anterior.
      if (await target.exists() && await _matches(target, release)) return target.path;
      // Sobras de versões antigas saem antes do download novo.
      await for (final entry in directory.list()) {
        if (entry is File) await entry.delete();
      }
      final response = await _client.send(http.Request('GET', Uri.parse('$baseUrl/app-equipe')));
      if (response.statusCode != 200) throw AppFailure.updateDownloadFailed;
      final partial = File('${target.path}.part');
      final sink = partial.openWrite();
      try {
        await response.stream.timeout(const Duration(seconds: 60)).pipe(sink);
      } finally {
        await sink.close();
      }
      if (!await _matches(partial, release)) {
        await partial.delete();
        throw AppFailure.updateDownloadFailed;
      }
      await partial.rename(target.path);
      return target.path;
    } on AppFailure {
      rethrow;
    } catch (_) {
      throw AppFailure.updateDownloadFailed;
    }
  }

  /// O arquivo é o que a central publicou: mesmo tamanho e mesmo resumo (SHA-256).
  Future<bool> _matches(File file, AppRelease release) async {
    if (await file.length() != release.size) return false;
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString() == release.sha256.toLowerCase();
  }

  @override
  Future<void> install(String path) async {
    try {
      await _channel.invokeMethod<void>('install', {'path': path});
    } catch (_) {
      throw AppFailure.updateInstallFailed;
    }
  }
}
