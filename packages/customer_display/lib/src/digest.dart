import 'package:cryptography/cryptography.dart';

/// SHA-256 em hexadecimal, sem carregar o arquivo inteiro na memória.
Future<String> sha256Hex(Stream<List<int>> content) async {
  final sink = Sha256().newHashSink();
  await content.forEach(sink.add);
  sink.close();
  final hash = await sink.hash();
  return [for (final byte in hash.bytes) byte.toRadixString(16).padLeft(2, '0')].join();
}
