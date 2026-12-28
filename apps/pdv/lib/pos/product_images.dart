import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../core/local_logger.dart';

/// Baixa a imagem do Catálogo pelo identificador. Nulo: a central não tem mais essa imagem.
typedef ProductImageDownload = Future<Uint8List?> Function(String accessToken, String imageId);

ProductImageDownload httpProductImages(String baseUrl, {http.Client? client}) {
  final connection = client ?? http.Client();
  return (accessToken, imageId) async {
    final response = await connection
        .get(Uri.parse('$baseUrl/terminals/product-images/$imageId'), headers: {'authorization': 'Bearer $accessToken'})
        .timeout(const Duration(seconds: 30));
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw HttpException('imagem do produto: ${response.statusCode}');
    return response.bodyBytes;
  };
}

/// Imagens dos produtos vendidos por peso, guardadas no aparelho para a tela de escolha funcionar sem
/// internet. O nome do arquivo é o identificador da imagem, e o conteúdo dela não muda: a cada
/// sincronização só desce o que falta, e o que nenhum produto usa mais sai.
class ProductImageStore {
  ProductImageStore({required this.directory, required this.download, this.logger});

  final Directory directory;
  final ProductImageDownload download;
  final LocalLogger? logger;

  static const maxBytes = 1024 * 1024;
  static final _id = RegExp(r'^[0-9a-f-]{36}$');
  bool _refreshing = false;

  /// A central não tem mais: não pede de novo até o PDV abrir outra vez.
  final _missing = <String>{};

  File _file(String id) => File('${directory.path}${Platform.pathSeparator}$id.webp');

  /// O arquivo da imagem, quando já está no aparelho.
  File? file(String? id) {
    if (id == null || !_id.hasMatch(id)) return null;
    final file = _file(id);
    return file.existsSync() ? file : null;
  }

  static bool _isWebp(Uint8List bytes) =>
      bytes.length >= 12 && bytes.length <= maxBytes &&
      String.fromCharCodes(bytes, 0, 4) == 'RIFF' && String.fromCharCodes(bytes, 8, 12) == 'WEBP';

  /// Deixa no aparelho só as imagens de [wanted], baixando as que faltam. Sem internet, fica com as
  /// que tem e tenta na próxima sincronização.
  Future<void> refresh(String accessToken, Set<String> wanted) async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      final ids = wanted.where(_id.hasMatch).toSet();
      if (directory.existsSync()) {
        for (final file in directory.listSync().whereType<File>()) {
          final name = file.uri.pathSegments.last;
          if (name.endsWith('.webp') && ids.contains(name.substring(0, name.length - 5))) continue;
          await file.delete();
        }
      }
      for (final id in ids) {
        if (_missing.contains(id) || _file(id).existsSync()) continue;
        final bytes = await download(accessToken, id);
        if (bytes == null) {
          _missing.add(id);
          continue;
        }
        if (!_isWebp(bytes)) {
          _missing.add(id);
          logger?.info('Imagem de produto recebida não confere', fields: {'image_id': id, 'size': bytes.length});
          continue;
        }
        await directory.create(recursive: true);
        // Grava ao lado e troca: nunca fica meio arquivo.
        final temporary = File('${_file(id).path}.tmp');
        await temporary.writeAsBytes(bytes, flush: true);
        await temporary.rename(_file(id).path);
      }
    } catch (error) {
      logger?.info('Imagens de produtos não desceram', fields: {'error': error.runtimeType.toString()});
    } finally {
      _refreshing = false;
    }
  }
}
