import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:print_share/print_share.dart';

import 'windows_system.dart';

/// Impressora do Windows conhecida pelo app: compartilhada ou não, com o nome que o PDV vê.
class PrinterEntry {
  PrinterEntry({required this.id, required this.windowsName, required this.label, required this.kind, this.shared = false});

  factory PrinterEntry.fromJson(Map<String, dynamic> json) => PrinterEntry(
    id: json['id'] as String,
    windowsName: json['windows_name'] as String,
    label: json['label'] as String,
    kind: PrinterKind.parse(json['kind'] as String?),
    shared: json['shared'] == true,
  );

  final String id;
  final String windowsName;
  String label;
  PrinterKind kind;
  bool shared;

  /// Ainda instalada no Windows (a que sumiu fica guardada, mas não aparece no PDV).
  bool installed = true;

  Map<String, Object?> toJson() => {'id': id, 'windows_name': windowsName, 'label': label, 'kind': kind.name, 'shared': shared};
}

/// PDV pareado.
class PairedTerminal {
  PairedTerminal({required this.id, required this.secret, required this.name, required this.pairedAt, this.lastUsedAt});

  final String id;
  final String secret;
  final String name;
  final DateTime pairedAt;
  DateTime? lastUsedAt;
}

/// Trabalho recebido, para a lista da tela. Sem conteúdo do trabalho, só o tamanho.
class JobRecord {
  JobRecord({required this.at, required this.terminal, required this.printer, required this.type, required this.bytes, this.failure});

  final DateTime at;
  final String terminal;
  final String printer;
  final JobType type;
  final int bytes;

  /// Motivo da falha (vazio: a fila do Windows aceitou).
  final String? failure;

  /// Como o trabalho terminou na fila (vazio: ainda acompanhando, ou não dá para acompanhar).
  QueueOutcome? outcome;
  QueueReason? reason;

  /// Texto da lista.
  String get label =>
      failure ??
      switch (outcome) {
        QueueOutcome.left => 'Saiu da fila',
        QueueOutcome.removed => 'Tirado da fila',
        QueueOutcome.stuck => 'Parado na fila${reason == null ? '' : ': ${reason!.label}'}',
        QueueOutcome.unconfirmed || null => 'Enviado à fila',
      };

  /// Não saiu (ou está parado).
  bool get problem => failure != null || outcome == QueueOutcome.stuck;
}

/// Nomes comuns de impressora térmica: a primeira escolha do tipo, que a pessoa pode trocar.
final _thermalName = RegExp(r'(t[eé]rmica|thermal|\bpos\b|mp-?\d|tm-?[a-z]?\d|bematech|elgin|daruma|sweda|tanca|i9|i7|jetway|epson tm|80 ?mm|58 ?mm)', caseSensitive: false);

/// UUID v7 (hora e sorteio), a chave primária das tabelas da central.
String newServerId(DateTime now) {
  final random = Random.secure();
  final time = now.millisecondsSinceEpoch;
  final bytes = [
    for (var shift = 40; shift >= 0; shift -= 8) (time >> shift) & 0xff,
    for (var i = 0; i < 10; i++) random.nextInt(256),
  ];
  bytes[6] = 0x70 | (bytes[6] & 0x0f);
  bytes[8] = 0x80 | (bytes[8] & 0x3f);
  final hex = [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

/// Estado do Suri Impressão: impressoras, PDVs pareados, código de pareamento e o que foi impresso.
/// Fica num arquivo JSON da pasta de dados; os segredos dos PDVs, protegidos pelo Windows (DPAPI).
class ShareState extends ChangeNotifier implements PrintShareHost {
  ShareState({required this.system, required this.file, required this.name, required this.version, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final SystemBridge system;
  final File file;
  @override
  final String name;
  @override
  final String version;
  final DateTime Function() _clock;

  final entries = <PrinterEntry>[];
  final terminals = <PairedTerminal>[];
  final jobs = <JobRecord>[];
  String _code = newPairingCode();

  /// Identidade na central: criada na primeira vez; a chave nunca sai deste computador para a rede da loja.
  String _centralId = '';
  String _centralToken = '';
  bool _introduced = false;

  /// Algum caixa já apresentou este computador à central.
  bool get introduced => _introduced;
  String get centralToken => _centralToken;
  VoidCallback? onIntroduced;

  /// Chamado quando sai um código novo (libera o pareamento travado).
  VoidCallback? onNewCode;

  @override
  String get pairingCode => _code;

  @override
  List<SharedPrinter> get printers => [
    for (final entry in entries)
      if (entry.shared && entry.installed) SharedPrinter(id: entry.id, name: entry.label, kind: entry.kind),
  ];

  @override
  String? secretOf(String keyId) => terminals.where((terminal) => terminal.id == keyId).firstOrNull?.secret;

  Future<void> load() async {
    if (await file.exists()) {
      final data = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      entries
        ..clear()
        ..addAll([for (final item in data['printers'] as List? ?? const []) PrinterEntry.fromJson((item as Map).cast())]);
      terminals.clear();
      for (final item in (data['terminals'] as List? ?? const []).cast<Map<String, dynamic>>()) {
        try {
          terminals.add(PairedTerminal(
            id: item['id'] as String,
            secret: system.unprotect(item['secret'] as String),
            name: item['name'] as String,
            pairedAt: DateTime.parse(item['paired_at'] as String),
            lastUsedAt: DateTime.tryParse(item['last_used_at'] as String? ?? ''),
          ));
        } catch (_) {
          // Segredo de outro usuário do Windows ou corrompido: o PDV pareia de novo.
        }
      }
      if (data['central'] case final Map<String, dynamic> central) {
        try {
          _centralToken = system.unprotect(central['token'] as String);
          _centralId = central['id'] as String;
          _introduced = central['introduced'] == true;
        } catch (_) {
          // Chave de outro usuário do Windows: nasce outra identidade, e o caixa apresenta de novo.
          _centralToken = '';
        }
      }
      final code = data['code'] as String?;
      if (code != null && RegExp(r'^\d{6}$').hasMatch(code)) _code = code;
    }
    refreshPrinters();
  }

  Future<void> save() async {
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(const JsonEncoder.withIndent('  ').convert({
      'code': _code,
      if (_centralToken.isNotEmpty)
        'central': {'id': _centralId, 'token': system.protect(_centralToken), 'introduced': _introduced},
      'printers': [for (final entry in entries) entry.toJson()],
      'terminals': [
        for (final terminal in terminals)
          {
            'id': terminal.id,
            'secret': system.protect(terminal.secret),
            'name': terminal.name,
            'paired_at': terminal.pairedAt.toUtc().toIso8601String(),
            'last_used_at': terminal.lastUsedAt?.toUtc().toIso8601String(),
          },
      ],
    }), flush: true);
    await temporary.rename(file.path);
  }

  /// Junta as impressoras instaladas agora: as novas entram sem compartilhar.
  void refreshPrinters() {
    final installed = system.installedPrinters();
    for (final entry in entries) {
      entry.installed = installed.contains(entry.windowsName);
    }
    for (final printer in installed) {
      if (entries.any((entry) => entry.windowsName == printer)) continue;
      entries.add(PrinterEntry(
        id: randomToken(9),
        windowsName: printer,
        label: printer,
        kind: _thermalName.hasMatch(printer) ? PrinterKind.thermal : PrinterKind.a4,
      ));
    }
    notifyListeners();
  }

  Future<void> updatePrinter(PrinterEntry entry, {bool? shared, PrinterKind? kind, String? label}) async {
    if (shared != null) entry.shared = shared;
    if (kind != null) entry.kind = kind;
    if (label != null && label.trim().isNotEmpty) entry.label = label.trim();
    notifyListeners();
    await save();
  }

  Future<void> newCode() async {
    _code = newPairingCode();
    onNewCode?.call();
    notifyListeners();
    await save();
  }

  Future<void> removeTerminal(PairedTerminal terminal) async {
    terminals.remove(terminal);
    notifyListeners();
    await save();
  }

  @override
  Future<({String id, String tokenHash})?> introduce() async {
    var changed = !_introduced;
    if (_centralToken.isEmpty) {
      _centralId = newServerId(_clock());
      _centralToken = randomToken(32);
      changed = true;
    }
    _introduced = true;
    if (changed) await save();
    onIntroduced?.call();
    final digest = await Sha256().hash(utf8.encode(_centralToken));
    return (id: _centralId, tokenHash: base64UrlEncode(digest.bytes).replaceAll('=', ''));
  }

  @override
  Future<void> addKey(PrintKey key, String terminalName) async {
    terminals.add(PairedTerminal(id: key.id, secret: key.secret, name: terminalName, pairedAt: _clock()));
    // Pareou: o código usado sai de circulação.
    _code = newPairingCode();
    notifyListeners();
    await save();
  }

  @override
  Future<QueueJob?> print(SharedPrinter printer, JobType type, Uint8List data, String keyId) async {
    final entry = entries.firstWhere((item) => item.id == printer.id);
    final terminal = terminals.where((item) => item.id == keyId).firstOrNull;
    final at = _clock();
    String? failure;
    QueueJob? queued;
    try {
      final document = 'Suri ${terminal?.name ?? 'PDV'}';
      if (type == JobType.escpos) {
        queued = await system.printRaw(entry.windowsName, data, document);
      } else {
        await system.printPdf(entry.windowsName, data, document);
      }
    } on PrintFailure catch (error) {
      failure = error.reason;
      rethrow;
    } catch (_) {
      failure = 'O Windows não conseguiu imprimir.';
      throw PrintFailure(failure);
    } finally {
      final record = JobRecord(at: at, terminal: terminal?.name ?? '?', printer: entry.label, type: type, bytes: data.length, failure: failure);
      jobs.insert(0, record);
      if (queued != null) _watch(queued, record);
      if (jobs.length > 100) jobs.removeLast();
      final previous = terminal?.lastUsedAt;
      terminal?.lastUsedAt = at;
      notifyListeners();
      // O último uso só vai ao arquivo de hora em hora, para não gravar a cada cupom.
      if (terminal != null && (previous == null || at.difference(previous) > const Duration(hours: 1))) await save();
    }
    return queued;
  }

  final _watches = <QueueWatch>{};

  void _watch(QueueJob job, JobRecord record) {
    late final QueueWatch watch;
    watch = QueueWatch(job, onChange: (outcome, reason) {
      record
        ..outcome = outcome
        ..reason = reason;
      if (outcome != QueueOutcome.stuck) _watches.remove(watch);
      notifyListeners();
    });
    _watches.add(watch);
  }

  @override
  void dispose() {
    for (final watch in _watches) {
      watch.close();
    }
    super.dispose();
  }
}
