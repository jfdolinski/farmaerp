import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'device.dart';
import 'errors.dart';
import 'format.dart';
import 'screens.dart';

/// A chave como vem no DANFE ou no leitor, sem espaços, pontos e traços.
String cleanAccessKey(String raw) => raw.replaceAll(RegExp('[^0-9A-Za-z]'), '').toUpperCase();

/// "Nota 1234 · série 1".
String invoiceLabel(Map<String, dynamic> invoice) => 'Nota ${invoice['number']} · série ${invoice['series']}';

String _cnpj(String value) => value.length != 14
    ? value
    : '${value.substring(0, 2)}.${value.substring(2, 5)}.${value.substring(5, 8)}/${value.substring(8, 12)}-${value.substring(12)}';

/// Recebimento de notas: o recebedor lê o código de barras do DANFE de cada nota do entregador
/// (a câmera fica aberta para ler várias em seguida) e, no fim, informa quantos volumes chegaram.
/// A central confere se a nota é da filial e registra quem recebeu, quando e os volumes.
class ReceivingScreen extends StatefulWidget {
  const ReceivingScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<ReceivingScreen> createState() => _ReceivingScreenState();
}

class _ReceivingScreenState extends State<ReceivingScreen> {
  bool _loading = true;
  AppFailure? _homeFailure;
  List<Map<String, dynamic>> _branches = const [];
  List<Map<String, dynamic>> _recent = const [];
  String? _branchId;

  /// As notas lidas nesta entrega.
  final _invoices = <Map<String, dynamic>>[];
  bool _camera = false;
  bool _checking = false;
  bool _sending = false;

  /// Resultado da última leitura: a nota que entrou na lista ou o erro.
  String? _lastRead;
  AppFailure? _failure;

  /// Identidade desta entrega: a mesma nos reenvios, para a central não gravar duas vezes.
  String _receiptId = newDeviceId();
  Map<String, dynamic>? _done;

  /// Última leitura da câmera, para não conferir o mesmo código a cada quadro.
  String? _lastCode;
  DateTime _lastCodeAt = DateTime.fromMillisecondsSinceEpoch(0);

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _homeFailure = null;
    });
    try {
      final data = await controller.call(controller.api.goodsReceiptHome);
      if (!mounted) return;
      List<Map<String, dynamic>> list(String key) => [for (final item in data[key] as List? ?? const []) item as Map<String, dynamic>];
      setState(() {
        _branches = list('branches');
        _recent = list('recent');
        if (!_branches.any((branch) => branch['id'] == _branchId)) {
          _branchId = _branches.isEmpty ? null : _branches.first['id'] as String;
        }
        _loading = false;
      });
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _homeFailure = failure;
        _loading = false;
      });
    }
  }

  /// Leitura da câmera: ignora o que não é chave de nota e o mesmo código repetido em seguida.
  void _scanned(String raw) {
    final key = cleanAccessKey(raw);
    if (key.length != 44) return;
    final now = DateTime.now();
    if (key == _lastCode && now.difference(_lastCodeAt) < const Duration(seconds: 4)) return;
    _lastCode = key;
    _lastCodeAt = now;
    _add(key);
  }

  /// Confere a chave na central e põe a nota na lista da entrega.
  Future<void> _add(String raw) async {
    final branchId = _branchId;
    if (_checking || _sending || branchId == null) return;
    final key = cleanAccessKey(raw);
    if (_invoices.any((invoice) => invoice['accessKey'] == key)) {
      setState(() {
        _failure = null;
        _lastRead = 'Esta nota já está na lista.';
      });
      return;
    }
    setState(() {
      _checking = true;
      _failure = null;
      _lastRead = null;
      _done = null;
    });
    try {
      final invoice = await controller.call((token) => controller.api.checkReceiptKey(token, branchId: branchId, accessKey: key));
      if (!mounted) return;
      HapticFeedback.mediumImpact();
      setState(() {
        _invoices.add(invoice);
        _lastRead = '${invoiceLabel(invoice)} lida.';
        _checking = false;
      });
    } on AppFailure catch (failure) {
      if (!mounted) return;
      HapticFeedback.heavyImpact();
      setState(() {
        _failure = failure;
        _checking = false;
      });
    }
  }

  Future<void> _typeKey() async {
    final typed = await showDialog<String>(context: context, builder: (_) => const _KeyDialog());
    if (typed != null && typed.isNotEmpty) await _add(typed);
  }

  Future<void> _finish() async {
    final branchId = _branchId;
    if (_sending || _invoices.isEmpty || branchId == null) return;
    final volumes = await showDialog<int>(
      context: context,
      builder: (_) => _VolumesDialog(invoices: _invoices.length, expected: InvoiceVolumes.of(_invoices)),
    );
    if (volumes == null || !mounted) return;
    setState(() {
      _sending = true;
      _failure = null;
      _lastRead = null;
      _camera = false;
    });
    try {
      final keys = [for (final invoice in _invoices) invoice['accessKey'] as String];
      final done = await controller.call(
        (token) => controller.api.registerGoodsReceipt(token, id: _receiptId, branchId: branchId, accessKeys: keys, volumes: volumes),
      );
      if (!mounted) return;
      setState(() {
        _done = done;
        _invoices.clear();
        _receiptId = newDeviceId();
        _sending = false;
      });
      await _load();
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _failure = failure;
        _sending = false;
      });
    }
  }

  Widget _invoiceTile(Map<String, dynamic> invoice, {VoidCallback? remove}) {
    final supplier = invoice['supplierName'] as String? ?? 'CNPJ ${_cnpj(invoice['emitterCnpj'] as String? ?? '')}';
    final total = invoice['total'];
    final known = invoice['known'] == true || invoice['invoiceId'] != null || total != null;
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: Icon(known ? Icons.receipt_long_outlined : Icons.hourglass_bottom_outlined),
      title: Text('${invoiceLabel(invoice)}${total is num ? ' · ${money(total)}' : ''}'),
      subtitle: Text(
        known ? '$supplier${invoiceVolumesText(invoice)}' : '$supplier\nO sistema ainda não tem esta nota: ela será buscada na Sefaz.',
      ),
      isThreeLine: !known,
      trailing: remove == null ? null : IconButton(tooltip: 'Tirar da lista', onPressed: remove, icon: const Icon(Icons.close)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final done = _done;
    final failure = _failure;
    final lastRead = _lastRead;
    Widget body;
    if (_loading && _branches.isEmpty) {
      body = const Center(child: CircularProgressIndicator());
    } else if (_homeFailure != null && _branches.isEmpty) {
      body = ListView(padding: const EdgeInsets.all(16), children: [FailureBox(failure: _homeFailure!, retry: _load)]);
    } else if (_branches.isEmpty) {
      body = ListView(
        padding: const EdgeInsets.all(16),
        children: const [Text('Você não está liberado para receber notas em nenhuma filial.', key: Key('receiving-no-branch'))],
      );
    } else {
      body = ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('Leia o código de barras do DANFE de cada nota que o entregador trouxe. No fim, informe os volumes.'),
          const SizedBox(height: 12),
          if (_branches.length > 1)
            DropdownButtonFormField<String>(
              key: const Key('receiving-branch'),
              initialValue: _branchId,
              decoration: const InputDecoration(labelText: 'Filial', border: OutlineInputBorder()),
              items: [for (final branch in _branches) DropdownMenuItem(value: branch['id'] as String, child: Text(branch['name'] as String))],
              // Trocar a filial com notas na lista misturaria entregas de lojas diferentes.
              onChanged: _invoices.isNotEmpty || _sending ? null : (value) => setState(() => _branchId = value),
            )
          else
            Text('Filial: ${_branches.first['name']}', key: const Key('receiving-branch-name'), style: theme.textTheme.titleMedium),
          const SizedBox(height: 12),
          if (_camera)
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: SizedBox(key: const Key('receiving-camera'), height: 180, child: controller.scanner(context, _scanned)),
            ),
          if (_camera) const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  key: const Key('receiving-scan'),
                  onPressed: _sending ? null : () => setState(() => _camera = !_camera),
                  icon: Icon(_camera ? Icons.videocam_off_outlined : Icons.qr_code_scanner),
                  label: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(_camera ? 'Fechar a câmera' : (_invoices.isEmpty ? 'Ler notas' : 'Ler mais notas')),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.outlined(
                key: const Key('receiving-type'),
                tooltip: 'Digitar a chave',
                onPressed: _sending ? null : _typeKey,
                icon: const Icon(Icons.dialpad),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_checking) const LinearProgressIndicator(),
          if (lastRead != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(lastRead, key: const Key('receiving-last'))),
          if (failure != null) FailureBox(failure: failure),
          if (done != null)
            Card(
              key: const Key('receiving-done'),
              color: theme.colorScheme.primaryContainer,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'Recebimento registrado na ${done['branchName']}: '
                  '${done['invoices'] == 1 ? '1 nota' : '${done['invoices']} notas'} e '
                  '${done['volumes'] == 1 ? '1 volume' : '${done['volumes']} volumes'}.',
                  style: theme.textTheme.titleMedium,
                ),
              ),
            ),
          if (_invoices.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              _invoices.length == 1 ? '1 nota nesta entrega' : '${_invoices.length} notas nesta entrega',
              key: const Key('receiving-count'),
              style: theme.textTheme.titleMedium,
            ),
            for (final invoice in _invoices)
              _invoiceTile(invoice, remove: _sending ? null : () => setState(() => _invoices.remove(invoice))),
            const SizedBox(height: 8),
            // Os volumes que as notas dizem, antes de o recebedor informar os dele.
            _VolumesNotice(volumes: InvoiceVolumes.of(_invoices), key: const Key('receiving-expected')),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const Key('receiving-finish'),
              onPressed: _sending || _checking ? null : _finish,
              icon: const Icon(Icons.check),
              label: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(_sending ? 'Registrando...' : 'Concluir e informar os volumes'),
              ),
            ),
          ],
          const SizedBox(height: 24),
          Text('Seus últimos recebimentos', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          if (_recent.isEmpty) const Text('Você ainda não registrou nenhum recebimento.', key: Key('receiving-empty')),
          for (final receipt in _recent)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text('${dayTime(receipt['receivedAt'] as String? ?? '')} · ${receipt['branchName']}'),
              subtitle: Text(
                '${(receipt['invoices'] as List).length == 1 ? '1 nota' : '${(receipt['invoices'] as List).length} notas'} · '
                '${receipt['volumes'] == 1 ? '1 volume' : '${receipt['volumes']} volumes'}',
              ),
              children: [for (final invoice in receipt['invoices'] as List) _invoiceTile(invoice as Map<String, dynamic>)],
            ),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Receber notas')),
      body: SafeArea(child: body),
    );
  }
}

/// Chave digitada (ou lida por um leitor ligado ao celular): só números, com o teclado numérico.
class _KeyDialog extends StatefulWidget {
  const _KeyDialog();

  @override
  State<_KeyDialog> createState() => _KeyDialogState();
}

class _KeyDialogState extends State<_KeyDialog> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final length = cleanAccessKey(_text.text).length;
    return AlertDialog(
      title: const Text('Chave de acesso'),
      content: TextField(
        key: const Key('receiving-key'),
        controller: _text,
        autofocus: true,
        keyboardType: TextInputType.number,
        maxLines: 3,
        minLines: 1,
        decoration: InputDecoration(
          border: const OutlineInputBorder(),
          helperText: 'Os 44 números que ficam abaixo do código de barras. $length de 44.',
          helperMaxLines: 2,
        ),
        onChanged: (_) => setState(() {}),
        onSubmitted: (value) => Navigator.pop(context, value),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
        FilledButton(
          key: const Key('receiving-key-ok'),
          onPressed: length == 44 ? () => Navigator.pop(context, _text.text) : null,
          child: const Text('Conferir'),
        ),
      ],
    );
  }
}

/// Volumes que as notas lidas informam no frete do XML: a soma das que informam, quantas têm o
/// XML sem os volumes e quantas o sistema ainda não tem.
class InvoiceVolumes {
  const InvoiceVolumes({required this.expected, required this.silent, required this.missing});

  /// Soma dos volumes das notas que informam (nulo: nenhuma informa).
  final int? expected;

  /// Notas com o XML no sistema, mas sem os volumes no frete.
  final int silent;

  /// Notas que o sistema ainda não tem (o XML vai ser buscado).
  final int missing;

  /// Todas as notas informam: dá para comparar com o que chegou.
  bool get complete => expected != null && silent == 0 && missing == 0;

  static InvoiceVolumes of(List<Map<String, dynamic>> invoices) {
    int? expected;
    var silent = 0;
    var missing = 0;
    for (final invoice in invoices) {
      final volumes = invoice['volumes'];
      if (volumes is num && volumes > 0) {
        expected = (expected ?? 0) + volumes.toInt();
      } else if (invoice['hasXml'] == true) {
        silent += 1;
      } else {
        missing += 1;
      }
    }
    return InvoiceVolumes(expected: expected, silent: silent, missing: missing);
  }

  /// "As notas informam 12 volumes." ou o aviso de que não informam.
  String get headline {
    final total = expected;
    if (total == null) return 'As notas não informam a quantidade de volumes.';
    final some = silent + missing > 0 ? ' (só das notas que informam)' : '';
    return total == 1 ? 'As notas informam 1 volume$some.' : 'As notas informam $total volumes$some.';
  }

  /// Avisos das notas sem o número, para o recebedor contar com cuidado.
  List<String> get warnings => [
    if (silent == 1) '1 nota não traz os volumes no XML.',
    if (silent > 1) '$silent notas não trazem os volumes no XML.',
    if (missing == 1) '1 nota ainda não tem o XML no sistema.',
    if (missing > 1) '$missing notas ainda não têm o XML no sistema.',
    if (silent + missing > 0) 'Sem esse número não dá para comparar: conte os volumes com atenção.',
  ];

  /// O que dizer do número digitado (nulo: confere ou não dá para comparar).
  String? difference(int received) {
    final total = expected;
    if (!complete || total == null || received == total) return null;
    return received < total
        ? 'Diferente das notas: faltam ${total - received} (as notas dizem $total).'
        : 'Diferente das notas: ${received - total} a mais (as notas dizem $total).';
  }
}

/// " · 3 volumes" na linha da nota; vazio quando o XML não informa.
String invoiceVolumesText(Map<String, dynamic> invoice) {
  final volumes = invoice['volumes'];
  if (volumes is num && volumes > 0) return volumes == 1 ? ' · 1 volume' : ' · ${volumes.toInt()} volumes';
  return invoice['hasXml'] == true ? ' · sem volumes no XML' : '';
}

/// Os volumes das notas e os avisos, na lista e na pergunta dos volumes.
class _VolumesNotice extends StatelessWidget {
  const _VolumesNotice({required this.volumes, super.key});

  final InvoiceVolumes volumes;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(volumes.headline, style: theme.textTheme.titleSmall),
        for (final warning in volumes.warnings)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.warning_amber_outlined, size: 18, color: theme.colorScheme.error),
                const SizedBox(width: 6),
                Expanded(child: Text(warning, style: TextStyle(color: theme.colorScheme.error))),
              ],
            ),
          ),
      ],
    );
  }
}

/// Quantidade de volumes da entrega, pedida no fim, com o que as notas dizem para comparar.
class _VolumesDialog extends StatefulWidget {
  const _VolumesDialog({required this.invoices, required this.expected});

  final int invoices;
  final InvoiceVolumes expected;

  @override
  State<_VolumesDialog> createState() => _VolumesDialogState();
}

class _VolumesDialogState extends State<_VolumesDialog> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  int? get _volumes {
    final value = int.tryParse(_text.text);
    return value != null && value >= 1 && value <= 9999 ? value : null;
  }

  @override
  Widget build(BuildContext context) {
    final volumes = _volumes;
    final difference = volumes == null ? null : widget.expected.difference(volumes);
    return AlertDialog(
      title: const Text('Quantos volumes chegaram?'),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.invoices == 1 ? 'Total de volumes da nota lida.' : 'Total de volumes das ${widget.invoices} notas lidas.'),
          const SizedBox(height: 12),
          _VolumesNotice(volumes: widget.expected, key: const Key('receiving-volumes-expected')),
          const SizedBox(height: 12),
          TextField(
            key: const Key('receiving-volumes'),
            controller: _text,
            autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
            decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Volumes'),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) {
              if (_volumes != null) Navigator.pop(context, _volumes);
            },
          ),
          if (difference != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '$difference Confira a contagem; se for isso mesmo, registre.',
                key: const Key('receiving-volumes-difference'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          if (volumes != null && difference == null && widget.expected.complete)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('Confere com as notas.', key: Key('receiving-volumes-match')),
            ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Voltar')),
        FilledButton(
          key: const Key('receiving-volumes-ok'),
          onPressed: volumes == null ? null : () => Navigator.pop(context, volumes),
          child: Text(difference == null ? 'Registrar' : 'Registrar assim mesmo'),
        ),
      ],
    );
  }
}
