import 'dart:io';

import 'package:flutter/material.dart';
import 'package:print_share/print_share.dart';

import 'share_state.dart';
import 'test_pages.dart';
import 'updater.dart';

/// As mesmas cores do PDV.
abstract final class Tones {
  static const ink = Color(0xFF1C2430);
  static const inkSoft = Color(0xFF4A5563);
  static const paper = Color(0xFFEEF1F4);
  static const surface = Color(0xFFFFFFFF);
  static const line = Color(0xFFCCD3DB);
  static const ok = Color(0xFF1E7A46);
  static const error = Color(0xFFB3261E);
}

String _two(int value) => value.toString().padLeft(2, '0');
String _moment(DateTime value) {
  final local = value.toLocal();
  return '${_two(local.day)}/${_two(local.month)} ${_two(local.hour)}:${_two(local.minute)}';
}

/// Tela única do Suri Impressão: onde o PDV encontra este computador, o código de pareamento, as
/// impressoras compartilhadas, os PDVs pareados e as últimas impressões.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.state, required this.addresses, this.startError, this.startsWithWindows, this.updater});

  final ShareState state;

  /// Endereços deste computador na rede da loja.
  final List<String> addresses;

  /// O servidor não abriu (porta ocupada): o app mostra o motivo no lugar do endereço.
  final String? startError;

  /// Abrir junto com o Windows (vazio: fora do Windows, sem a opção).
  final ValueNotifier<bool>? startsWithWindows;

  /// Atualização automática (vazio: sem central configurada).
  final AppUpdater? updater;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  String? _message;
  bool _messageError = false;

  ShareState get state => widget.state;

  void _say(String text, {bool error = false}) => setState(() {
    _message = text;
    _messageError = error;
  });

  Future<void> _test(PrinterEntry entry) async {
    final now = DateTime.now();
    try {
      if (entry.kind == PrinterKind.thermal) {
        await state.system.printRaw(entry.windowsName, thermalTestPage(entry.label, state.name, now), 'Teste do Suri Impressão');
      } else {
        await state.system.printPdf(entry.windowsName, await a4TestPage(entry.label, state.name, now), 'Teste do Suri Impressão');
      }
      _say('Teste enviado para ${entry.label}.');
    } on PrintFailure catch (failure) {
      _say('${entry.label}: ${failure.reason}', error: true);
    } catch (_) {
      _say('${entry.label}: o Windows não conseguiu imprimir.', error: true);
    }
  }

  Future<void> _rename(PrinterEntry entry) async {
    final controller = TextEditingController(text: entry.label);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Nome que aparece no PDV'),
        content: TextField(
          key: const Key('printer-label'),
          controller: controller,
          autofocus: true,
          maxLength: 60,
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(context, controller.text), child: const Text('Salvar')),
        ],
      ),
    );
    if (name != null) await state.updatePrinter(entry, label: name);
  }

  Future<void> _remove(PairedTerminal terminal) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remover ${terminal.name}?'),
        content: const Text('Esse PDV deixa de imprimir aqui até ser pareado de novo com o código.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Remover')),
        ],
      ),
    );
    if (sure == true) await state.removeTerminal(terminal);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([state, ?widget.updater]),
      builder: (context, _) => Scaffold(
        backgroundColor: Tones.paper,
        body: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            _header(),
            const SizedBox(height: 16),
            _connection(),
            const SizedBox(height: 16),
            _printers(),
            const SizedBox(height: 16),
            _terminals(),
            const SizedBox(height: 16),
            _jobs(),
          ],
        ),
      ),
    );
  }

  Widget _header() => Row(
    children: [
      Image.asset('assets/suri_figure.png', height: 48),
      const SizedBox(width: 12),
      const Text('suri', style: TextStyle(fontFamily: 'Outfit', fontWeight: FontWeight.w300, fontSize: 36, color: Tones.ink)),
      const SizedBox(width: 12),
      const Text('Impressão', style: TextStyle(fontSize: 22, color: Tones.inkSoft)),
      const Spacer(),
      if (widget.updater?.ready case final next?) ...[
        FilledButton(
          key: const Key('update-now'),
          onPressed: widget.updater!.installing ? null : widget.updater!.apply,
          child: Text(widget.updater!.installing ? 'Atualizando…' : 'Atualizar para a versão $next'),
        ),
        const SizedBox(width: 12),
      ],
      Text('Versão ${state.version}', style: const TextStyle(color: Tones.inkSoft)),
    ],
  );

  Widget _card(String title, List<Widget> children, {Widget? action}) => Container(
    padding: const EdgeInsets.all(20),
    decoration: BoxDecoration(
      color: Tones.surface,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Tones.line),
      boxShadow: const [BoxShadow(color: Color(0x14000000), blurRadius: 8, offset: Offset(0, 2))],
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: Tones.ink))),
            ?action,
          ],
        ),
        const SizedBox(height: 12),
        ...children,
      ],
    ),
  );

  Widget _connection() {
    final error = widget.startError;
    final startup = widget.startsWithWindows;
    return _card('Como o PDV encontra este computador', [
      if (error != null)
        Text(error, key: const Key('start-error'), style: const TextStyle(color: Tones.error, fontWeight: FontWeight.w600))
      else ...[
        const Text('No PDV, em Configuração › Impressora, escolha "Servidor de impressão da loja". Ele acha este computador sozinho; digite só o código:'),
        const SizedBox(height: 12),
        Wrap(
          spacing: 32,
          runSpacing: 12,
          children: [
            _big('Código de pareamento', state.pairingCode, key: const Key('pairing-code')),
            _big('Endereço (se o PDV não achar)', widget.addresses.isEmpty ? 'Sem rede' : widget.addresses.join('  ou  '), key: const Key('address')),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          'Computador ${state.name}, porta $printSharePort. O código vale para um PDV e muda sozinho depois de cada pareamento. '
          'Fechar esta janela não para o compartilhamento: o Suri Impressão continua no ícone perto do relógio (para sair, clique nele com o botão direito).',
          style: const TextStyle(color: Tones.inkSoft),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            OutlinedButton(key: const Key('new-code'), onPressed: state.newCode, child: const Text('Gerar outro código')),
            const SizedBox(width: 16),
            if (startup != null)
              ValueListenableBuilder(
                valueListenable: startup,
                builder: (context, value, _) => Row(
                  children: [
                    Switch(key: const Key('autostart'), value: value, onChanged: (on) => startup.value = on),
                    const Text('Abrir junto com o Windows'),
                  ],
                ),
              ),
          ],
        ),
      ],
      if (_message != null) ...[
        const SizedBox(height: 12),
        Text(_message!, key: const Key('message'), style: TextStyle(color: _messageError ? Tones.error : Tones.ok)),
      ],
    ]);
  }

  Widget _big(String label, String value, {Key? key}) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: const TextStyle(color: Tones.inkSoft)),
      SelectableText(value, key: key, style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w600, color: Tones.ink, letterSpacing: 1)),
    ],
  );

  Widget _printers() => _card(
    'Impressoras deste computador',
    [
      if (state.entries.isEmpty) const Text('Nenhuma impressora instalada no Windows.'),
      for (final entry in state.entries)
        Padding(
          key: Key('printer-${entry.windowsName}'),
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              Switch(
                key: Key('share-${entry.windowsName}'),
                value: entry.shared,
                onChanged: entry.installed ? (on) => state.updatePrinter(entry, shared: on) : null,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(entry.label, style: const TextStyle(fontWeight: FontWeight.w600, color: Tones.ink)),
                    Text(
                      entry.installed
                          ? (entry.label == entry.windowsName ? 'No Windows com este nome' : 'No Windows: ${entry.windowsName}')
                          : 'Não está mais instalada no Windows',
                      style: TextStyle(color: entry.installed ? Tones.inkSoft : Tones.error),
                    ),
                  ],
                ),
              ),
              DropdownButton<PrinterKind>(
                key: Key('kind-${entry.windowsName}'),
                value: entry.kind,
                items: [for (final kind in PrinterKind.values) DropdownMenuItem(value: kind, child: Text(kind.label))],
                onChanged: (kind) => state.updatePrinter(entry, kind: kind),
              ),
              const SizedBox(width: 8),
              TextButton(onPressed: () => _rename(entry), child: const Text('Renomear')),
              TextButton(
                key: Key('test-${entry.windowsName}'),
                onPressed: entry.installed ? () => _test(entry) : null,
                child: const Text('Imprimir teste'),
              ),
            ],
          ),
        ),
    ],
    action: TextButton(key: const Key('refresh'), onPressed: state.refreshPrinters, child: const Text('Procurar impressoras')),
  );

  Widget _terminals() => _card('PDVs pareados', [
    if (state.terminals.isEmpty) const Text('Nenhum PDV pareado ainda. Use o código acima no PDV.'),
    for (final terminal in state.terminals)
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Expanded(child: Text(terminal.name, style: const TextStyle(fontWeight: FontWeight.w600, color: Tones.ink))),
            Text(
              terminal.lastUsedAt == null ? 'Pareado em ${_moment(terminal.pairedAt)}' : 'Última impressão ${_moment(terminal.lastUsedAt!)}',
              style: const TextStyle(color: Tones.inkSoft),
            ),
            const SizedBox(width: 12),
            TextButton(key: Key('remove-${terminal.id}'), onPressed: () => _remove(terminal), child: const Text('Remover')),
          ],
        ),
      ),
  ]);

  Widget _jobs() => _card('Últimas impressões', [
    if (state.jobs.isEmpty) const Text('Nada impresso desde que o app abriu.'),
    for (final job in state.jobs.take(20))
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            SizedBox(width: 110, child: Text(_moment(job.at))),
            Expanded(child: Text('${job.terminal} → ${job.printer} (${job.type == JobType.pdf ? 'PDF' : 'cupom'})')),
            Text(
              job.label,
              style: TextStyle(color: job.problem ? Tones.error : Tones.ok, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
  ]);
}

/// Endereços IPv4 deste computador na rede (sem o da própria máquina).
Future<List<String>> localAddresses() async {
  try {
    final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
    return [
      for (final interface in interfaces)
        for (final address in interface.addresses)
          if (!address.isLoopback && !address.address.startsWith('169.254.')) address.address,
    ];
  } catch (_) {
    return const [];
  }
}
