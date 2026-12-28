import 'dart:async';

import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:print_share/print_share.dart';

import '../core/error_display.dart';
import '../core/secret_store.dart';
import '../local/local_database.dart';
import '../ui/caps.dart';
import '../ui/pdv_theme.dart';
import '../ui/pdv_window.dart';
import 'print_share_locator.dart';
import 'shared_printer.dart';

/// Janela do servidor de impressão da loja (Suri Impressão): procura o computador na rede, pareia com o
/// código (o endereço digitado fica de alternativa) e escolhe a térmica do comprovante e a A4 do DANFE. Volta `true` quando algo foi salvo.
Future<bool> showPrintShareSetup(
  BuildContext context, {
  required LocalDatabase database,
  required SecretStore secrets,
  required String terminalName,
  PrintShareConnect connect = defaultPrintShareConnect,
  Future<List<FoundPrintServer>> Function() find = findPrintServers,
  PrintServerSearch search = searchPrintServer,
}) async {
  final saved = await showDialog<bool>(
    context: context,
    routeSettings: const RouteSettings(name: 'suri-impressao'),
    builder: (context) => _PrintShareSetup(
      database: database,
      secrets: secrets,
      terminalName: terminalName,
      connect: connect,
      find: find,
      search: search,
    ),
  );
  return saved ?? false;
}

class _PrintShareSetup extends StatefulWidget {
  const _PrintShareSetup({
    required this.database,
    required this.secrets,
    required this.terminalName,
    required this.connect,
    required this.find,
    required this.search,
  });

  final LocalDatabase database;
  final SecretStore secrets;
  final String terminalName;
  final PrintShareConnect connect;
  final Future<List<FoundPrintServer>> Function() find;
  final PrintServerSearch search;

  @override
  State<_PrintShareSetup> createState() => _PrintShareSetupState();
}

class _PrintShareSetupState extends State<_PrintShareSetup> {
  late final _address = TextEditingController(text: _current == null ? '' : _addressText(_current!));
  final _code = TextEditingController();
  PrintShareSettings? _current;
  List<SharedPrinter>? _printers;
  String? _thermal;
  String? _a4;
  ErrorDisplay? _error;
  bool _busy = false;

  /// Pareado, mas o servidor não aceita mais (PDV removido lá): precisa do código de novo.
  bool _needsCode = true;

  /// Computadores achados na rede (nulo: ainda procurando) e o escolhido.
  List<FoundPrintServer>? _found;
  FoundPrintServer? _server;

  /// Endereço digitado em vez de escolhido na lista.
  bool _manual = false;
  bool _scanning = false;

  late final _locator = PrintShareLocator(
    database: widget.database,
    secrets: widget.secrets,
    connect: widget.connect,
    search: widget.search,
  );

  static String _addressText(PrintShareSettings settings) =>
      settings.port == printSharePort ? settings.host : '${settings.host}:${settings.port}';

  @override
  void initState() {
    super.initState();
    _current = PrintShareSettings.read(widget.database);
    _thermal = _current?.thermalId;
    _a4 = _current?.a4Id;
    if (_current != null) {
      _needsCode = false;
      _loadPrinters();
    } else {
      _scan();
    }
  }

  /// Procura o Suri Impressão na rede. Um só já vem escolhido; nenhum, abre o endereço para digitar.
  Future<void> _scan() async {
    if (_scanning) return;
    setState(() {
      _scanning = true;
      _found = null;
      _server = null;
    });
    var found = const <FoundPrintServer>[];
    try {
      found = await widget.find();
    } catch (_) {
      // Sem rede neste computador: segue com o endereço digitado.
    }
    if (!mounted) return;
    setState(() {
      _scanning = false;
      _found = found;
      if (found.isEmpty) _manual = true;
      if (!_manual) _server = found.where((s) => s.host == _current?.host).firstOrNull ?? (found.length == 1 ? found.single : null);
    });
  }

  @override
  void dispose() {
    _address.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on PrintShareException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = ErrorDisplay.fromCode(printShareErrorCode(error.error));
        if (error.error == PrintShareError.unauthorized) _needsCode = true;
      });
      if (_needsCode && _found == null) unawaited(_scan());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadPrinters() => _run(() async {
    final printers = await _locator.run((client) => client.printers(), force: true);
    if (!mounted) return;
    setState(() {
      _printers = printers;
      // A escolhida que sumiu do servidor deixa de valer.
      if (!printers.any((p) => p.id == _thermal && p.kind == PrinterKind.thermal)) _thermal = null;
      if (!printers.any((p) => p.id == _a4 && p.kind == PrinterKind.a4)) _a4 = null;
    });
  });

  Future<void> _pair() async {
    final server = _server;
    final address = _manual || server == null ? parsePrintShareAddress(_address.text) : (host: server.host, port: server.port);
    if (address == null || !RegExp(r'^\d{6}$').hasMatch(_code.text.trim())) {
      setState(() => _error = ErrorDisplay.fromCode(address == null ? 'FA332' : 'FA333'));
      return;
    }
    await _run(() async {
      final client = widget.connect(address.host, address.port, null);
      final info = await client.info();
      final key = await client.pair(_code.text.trim(), widget.terminalName);
      await widget.secrets.write(printShareSecretKey, key.secret);
      // O código já foi gasto: o pareamento fica guardado mesmo sem escolher as impressoras agora.
      final settings = PrintShareSettings(host: address.host, port: address.port, keyId: key.id, server: info.name);
      settings.write(widget.database);
      _code.clear();
      setState(() {
        _current = settings;
        _needsCode = false;
      });
    });
    if (_current != null && !_needsCode) await _loadPrinters();
  }

  void _save() {
    // O endereço pode ter mudado com a janela aberta.
    final saved = PrintShareSettings.read(widget.database);
    final settings = saved?.keyId == _current!.keyId ? saved! : _current!;
    final printers = _printers ?? const <SharedPrinter>[];
    String? nameOf(String? id) => printers.where((p) => p.id == id).firstOrNull?.name;
    PrintShareSettings(
      host: settings.host,
      port: settings.port,
      keyId: settings.keyId,
      server: settings.server,
      thermalId: _thermal,
      thermalName: nameOf(_thermal),
      a4Id: _a4,
      a4Name: nameOf(_a4),
    ).write(widget.database);
    Navigator.pop(context, true);
  }

  Future<void> _unpair() async {
    await widget.secrets.delete(printShareSecretKey);
    PrintShareSettings.clear(widget.database);
    if (mounted) Navigator.pop(context, true);
  }

  Widget _choice(String label, String? value, String? group, ValueChanged<String?> onChanged, {Key? key}) => ListTile(
    key: key,
    dense: true,
    leading: Icon(value == group ? Icons.radio_button_checked : Icons.radio_button_unchecked, color: PdvColors.ink),
    title: Text(label),
    onTap: () => setState(() => onChanged(value)),
  );

  /// Lista dos computadores achados, com o endereço digitado como última opção.
  List<Widget> _servers() {
    final found = _found;
    return [
      const Text('Computador das impressoras', style: TextStyle(fontWeight: FontWeight.w700)),
      if (found == null)
        const ListTile(
          key: Key('print-share-searching'),
          dense: true,
          leading: SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2)),
          title: Text('Procurando o Suri Impressão na rede…'),
        )
      else if (found.isEmpty)
        const Text('Nenhum Suri Impressão encontrado. Confira se ele está aberto e na mesma rede, ou digite o endereço que ele mostra.'),
      for (final server in found ?? const <FoundPrintServer>[])
        ListTile(
          key: Key('print-share-server-${server.host}'),
          dense: true,
          leading: Icon(!_manual && _server == server ? Icons.radio_button_checked : Icons.radio_button_unchecked, color: PdvColors.ink),
          title: Text(server.name),
          subtitle: Text(server.host),
          onTap: () => setState(() {
            _manual = false;
            _server = server;
          }),
        ),
      ListTile(
        key: const Key('print-share-manual'),
        dense: true,
        leading: Icon(_manual ? Icons.radio_button_checked : Icons.radio_button_unchecked, color: PdvColors.ink),
        title: const Text('Digitar o endereço'),
        onTap: () => setState(() => _manual = true),
      ),
      if (_manual)
        TextField(
          key: const Key('print-share-address'),
          controller: _address,
          decoration: const InputDecoration(labelText: 'Endereço'),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final current = _current;
    final printers = _printers;
    final thermals = [for (final p in printers ?? const <SharedPrinter>[]) if (p.kind == PrinterKind.thermal) p];
    final a4s = [for (final p in printers ?? const <SharedPrinter>[]) if (p.kind == PrinterKind.a4) p];
    final error = _error;
    return PdvWindow(
      key: const Key('print-share-setup'),
      size: PdvWindowSize.compact,
      title: 'Servidor de impressão da loja',
      subtitle: current == null || _needsCode ? 'Suri Impressão no computador das impressoras' : 'Pareado com ${current.server}',
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_needsCode) ...[
            const Text('No computador das impressoras, abra o Suri Impressão e digite aqui o código que ele mostra.'),
            const SizedBox(height: 12),
            ..._servers(),
            const SizedBox(height: 8),
            TextField(
              key: const Key('print-share-code'),
              controller: _code,
              autofocus: true,
              keyboardType: TextInputType.number,
              maxLength: 6,
              decoration: const InputDecoration(labelText: 'Código de pareamento'),
              onSubmitted: (_) => _busy || (!_manual && _server == null) ? null : _pair(),
            ),
          ] else if (printers == null && error == null)
            const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator()))
          else if (printers != null) ...[
            const Text('Térmica do comprovante', style: TextStyle(fontWeight: FontWeight.w700)),
            if (thermals.isEmpty) const Text('Nenhuma térmica compartilhada no servidor.'),
            for (final p in thermals) _choice(p.name, p.id, _thermal, (v) => _thermal = v, key: Key('print-share-thermal-${p.id}')),
            _choice('Nenhuma: comprovante como está hoje', null, _thermal, (v) => _thermal = v, key: const Key('print-share-thermal-none')),
            const SizedBox(height: 12),
            const Text('A4 do DANFE', style: TextStyle(fontWeight: FontWeight.w700)),
            if (a4s.isEmpty) const Text('Nenhuma A4 compartilhada no servidor.'),
            for (final p in a4s) _choice(p.name, p.id, _a4, (v) => _a4 = v, key: Key('print-share-a4-${p.id}')),
            _choice('Nenhuma: DANFE na impressora deste computador', null, _a4, (v) => _a4 = v, key: const Key('print-share-a4-none')),
          ],
          if (error != null) ...[
            const SizedBox(height: 12),
            Text(error.message, key: const Key('print-share-error'), style: const TextStyle(color: PdvColors.attention, fontWeight: FontWeight.w700)),
            Text(error.action),
            Text(error.reference, style: Theme.of(context).textTheme.bodySmall),
          ],
        ],
      ),
      actions: [
        if (current != null)
          TextButton(key: const Key('print-share-unpair'), onPressed: _busy ? null : _unpair, child: const Text('Desparear')),
        if (_needsCode)
          TextButton(
            key: const Key('print-share-search'),
            onPressed: _busy || _scanning
                ? null
                : () {
                    _manual = false;
                    _scan();
                  },
            child: const Text('Procurar de novo'),
          ),
        if (current != null && !_needsCode && error != null)
          TextButton(onPressed: _busy ? null : _loadPrinters, child: const Text('Tentar de novo')),
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancelar')),
        if (_needsCode)
          FilledButton(key: const Key('print-share-pair'), onPressed: _busy || (!_manual && _server == null) ? null : _pair, child: const Text('Parear'))
        else
          FilledButton(key: const Key('print-share-save'), onPressed: _busy || printers == null ? null : _save, child: const Text('Salvar')),
      ],
    );
  }
}
