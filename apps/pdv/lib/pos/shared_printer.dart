import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:print_share/print_share.dart';

import '../core/secret_store.dart';
import '../local/local_database.dart';
import 'danfe_printer.dart';
import 'receipt.dart';
import 'receipt_raster.dart';

/// Servidor de impressão da loja (Suri Impressão) guardado no banco local, sem o segredo.
const printShareSetting = 'print_share';

/// Segredo do pareamento, na guarda do sistema (nunca no banco local).
const printShareSecretKey = 'print_share_secret';

/// Valor de `printer` quando o comprovante vai para a térmica do servidor.
const sharedPrinterValue = 'share';

/// Cria o cliente do servidor. Trocável nos testes.
typedef PrintShareConnect = PrintShareClient Function(String host, int port, PrintKey? key);

PrintShareClient defaultPrintShareConnect(String host, int port, PrintKey? key) =>
    PrintShareClient(host: host, port: port, key: key);

/// O servidor pareado e as impressoras escolhidas dele.
class PrintShareSettings {
  const PrintShareSettings({
    required this.host,
    required this.port,
    required this.keyId,
    required this.server,
    this.thermalId,
    this.thermalName,
    this.a4Id,
    this.a4Name,
  });

  factory PrintShareSettings.fromJson(Map<String, dynamic> json) => PrintShareSettings(
    host: json['host'] as String,
    port: json['port'] as int? ?? printSharePort,
    keyId: json['key_id'] as String,
    server: json['server'] as String? ?? '',
    thermalId: json['thermal_id'] as String?,
    thermalName: json['thermal_name'] as String?,
    a4Id: json['a4_id'] as String?,
    a4Name: json['a4_name'] as String?,
  );

  final String host;
  final int port;
  final String keyId;

  /// Nome do computador das impressoras.
  final String server;
  final String? thermalId;
  final String? thermalName;
  final String? a4Id;
  final String? a4Name;

  Map<String, Object?> toJson() => {
    'host': host,
    'port': port,
    'key_id': keyId,
    'server': server,
    'thermal_id': thermalId,
    'thermal_name': thermalName,
    'a4_id': a4Id,
    'a4_name': a4Name,
  };

  static PrintShareSettings? read(LocalDatabase database) {
    final value = database.setting(printShareSetting);
    if (value == null || value.isEmpty) return null;
    try {
      return PrintShareSettings.fromJson(jsonDecode(value) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  void write(LocalDatabase database) => database.setSetting(printShareSetting, jsonEncode(toJson()));

  static void clear(LocalDatabase database) => database.setSetting(printShareSetting, null);
}

/// Endereço digitado: "192.168.0.20" ou "192.168.0.20:47640". Vazio quando não serve.
({String host, int port})? parsePrintShareAddress(String text) {
  final value = text.trim();
  final match = RegExp(r'^([A-Za-z0-9.\-]+)(?::(\d{1,5}))?$').firstMatch(value);
  if (match == null) return null;
  final port = match.group(2) == null ? printSharePort : int.parse(match.group(2)!);
  if (port < 1 || port > 65535) return null;
  return (host: match.group(1)!, port: port);
}

/// Código do catálogo para a falha do servidor.
String printShareErrorCode(PrintShareError error) => switch (error) {
  PrintShareError.wrongCode => 'FA333',
  PrintShareError.locked => 'FA334',
  PrintShareError.unauthorized || PrintShareError.printerMissing => 'FA336',
  PrintShareError.offline || PrintShareError.protocol => 'FA332',
  PrintShareError.tooLarge || PrintShareError.printFailed => 'FA331',
};

/// O comprovante não saiu no servidor e ficou em PDF: o caixa mostra [code] e segue.
class SharedPrintFallback implements Exception {
  const SharedPrintFallback(this.code, this.cause);

  final String code;
  final Object cause;

  @override
  String toString() => 'SharedPrintFallback($code, $cause)';
}

/// Comprovante na térmica do servidor de impressão. Se o servidor não imprimir, o comprovante vai
/// para o PDF e o caixa avisa ([SharedPrintFallback]); a venda nunca para por causa disso.
class SharedReceiptPrinter implements QueuedReceiptPrinter {
  SharedReceiptPrinter({
    required this.settings,
    required this.secrets,
    required this.fallback,
    this.connect = defaultPrintShareConnect,
  });

  final PrintShareSettings settings;
  final SecretStore secrets;
  final ReceiptPrinter fallback;
  final PrintShareConnect connect;

  @override
  String get description => '${settings.thermalName ?? 'Térmica'} (servidor ${settings.server})';

  @override
  Future<void> print(String saleCode, List<ReceiptLine> lines) => printQueued(saleCode, lines);

  @override
  Future<QueueJob?> printQueued(String saleCode, List<ReceiptLine> lines) async {
    try {
      final secret = await secrets.read(printShareSecretKey);
      if (secret == null) throw const PrintShareException(PrintShareError.unauthorized);
      final client = connect(settings.host, settings.port, PrintKey(id: settings.keyId, secret: secret));
      return await client.printEscPos(settings.thermalId!, await escPosWithImages(lines));
    } on PrintShareException catch (error) {
      await fallback.print(saleCode, lines);
      // Para o operador só importa: PDV ou impressora não aceitos (parear de novo) ou o resto (PDF).
      final refused = error.error == PrintShareError.unauthorized || error.error == PrintShareError.printerMissing;
      throw SharedPrintFallback(refused ? 'FA336' : 'FA331', error);
    }
  }
}

/// DANFE A4: na A4 do servidor quando há uma escolhida; senão (ou se o servidor falhar), pelo
/// Windows deste computador, como antes.
class RoutedDanfePrinter implements DanfePrinter {
  RoutedDanfePrinter({
    required this.database,
    required this.secrets,
    required this.local,
    this.connect = defaultPrintShareConnect,
  });

  final LocalDatabase database;
  final SecretStore secrets;
  final WindowsDanfePrinter local;
  final PrintShareConnect connect;

  @override
  Future<({DanfeResult result, File file})> print(String accessKey, Uint8List pdf) async {
    final settings = PrintShareSettings.read(database);
    final printerId = settings?.a4Id;
    if (settings == null || printerId == null) return local.print(accessKey, pdf);
    final file = await local.save(accessKey, pdf);
    try {
      final secret = await secrets.read(printShareSecretKey);
      if (secret == null) throw const PrintShareException(PrintShareError.unauthorized);
      await connect(settings.host, settings.port, PrintKey(id: settings.keyId, secret: secret)).printPdf(printerId, pdf);
      return (result: DanfeResult.printed, file: file);
    } on PrintShareException {
      final here = await local.print(accessKey, pdf);
      return (result: here.result == DanfeResult.printed ? DanfeResult.printedHere : here.result, file: here.file);
    }
  }
}
