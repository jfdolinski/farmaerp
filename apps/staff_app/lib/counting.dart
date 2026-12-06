import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app.dart';
import 'errors.dart';
import 'format.dart';
import 'screens.dart';

/// O código como vem da câmera, do leitor ou do teclado: sem espaços.
String cleanBarcode(String raw) => raw.replaceAll(RegExp(r'\s'), '');

/// "2,5" ou "2.5" → 2.5; vazio, negativo ou com mais de três casas → nulo.
num? parseQuantity(String text) {
  final clean = text.trim().replaceAll(',', '.');
  if (!RegExp(r'^\d{1,7}(\.\d{1,3})?$').hasMatch(clean)) return null;
  final value = num.parse(clean);
  return value == value.roundToDouble() ? value.toInt() : value;
}

String _progress(List items) {
  final done = items.where((item) => (item as Map)['countedQuantity'] != null).length;
  return '$done de ${items.length} contados';
}

/// Contagem por amostra: as contagens que foram agendadas para a pessoa. A contagem é cega — o
/// app não recebe o saldo do sistema.
class CountingScreen extends StatefulWidget {
  const CountingScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<CountingScreen> createState() => _CountingScreenState();
}

class _CountingScreenState extends State<CountingScreen> {
  bool _loading = true;
  AppFailure? _failure;
  List<Map<String, dynamic>> _counts = const [];

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _failure = null;
    });
    try {
      final data = await controller.call(controller.api.sampleCounts);
      if (!mounted) return;
      setState(() {
        _counts = [for (final count in data['counts'] as List? ?? const []) count as Map<String, dynamic>];
        _loading = false;
      });
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _failure = failure;
        _loading = false;
      });
    }
  }

  Future<void> _open(Map<String, dynamic> count) async {
    await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => SampleCountScreen(controller: controller, count: count)));
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final failure = _failure;
    Widget body;
    if (_loading && _counts.isEmpty) {
      body = const Center(child: CircularProgressIndicator());
    } else if (failure != null) {
      body = ListView(padding: const EdgeInsets.all(16), children: [FailureBox(failure: failure, retry: _load)]);
    } else if (_counts.isEmpty) {
      body = ListView(
        padding: const EdgeInsets.all(16),
        children: const [Text('Não há contagem para você agora.', key: Key('counting-empty'))],
      );
    } else {
      body = RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            const Text('Escolha a contagem. Conte o que está na prateleira: o sistema não mostra o saldo.'),
            const SizedBox(height: 12),
            for (final count in _counts)
              Card(
                child: ListTile(
                  key: Key('counting-${count['id']}'),
                  leading: const Icon(Icons.inventory_2_outlined, color: suriOrange),
                  title: Text(count['name'] as String),
                  subtitle: Text('${count['branchName']} · ${_progress(count['items'] as List)}'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(count),
                ),
              ),
          ],
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Contagem de estoque')),
      body: SafeArea(child: body),
    );
  }
}

/// Uma contagem: lê o código de barras (câmera, leitor ligado ao celular ou teclado), acha o
/// produto na lista e pede a quantidade. O campo do código não abre o teclado sozinho — quem usa
/// leitor não perde meia tela; o ícone ao lado chama o teclado numérico.
class SampleCountScreen extends StatefulWidget {
  const SampleCountScreen({super.key, required this.controller, required this.count});

  final AppController controller;
  final Map<String, dynamic> count;

  @override
  State<SampleCountScreen> createState() => _SampleCountScreenState();
}

class _SampleCountScreenState extends State<SampleCountScreen> {
  final _code = TextEditingController();
  final _focus = FocusNode();
  late final List<Map<String, dynamic>> _items = [for (final item in widget.count['items'] as List) Map<String, dynamic>.of(item as Map<String, dynamic>)];

  /// O teclado numérico só aparece quando a pessoa pede.
  bool _keyboard = false;
  bool _camera = false;
  bool _asking = false;
  bool _done = false;
  String? _message;
  AppFailure? _failure;

  /// Última leitura da câmera, para não abrir o mesmo produto a cada quadro.
  String? _lastCode;
  DateTime _lastCodeAt = DateTime.fromMillisecondsSinceEpoch(0);

  AppController get controller => widget.controller;

  @override
  void dispose() {
    _code.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// Liga ou desliga o teclado numérico. O campo perde e retoma o foco para o sistema trocar o teclado.
  void _toggleKeyboard() {
    setState(() => _keyboard = !_keyboard);
    _focus.unfocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  void _scanned(String raw) {
    final code = cleanBarcode(raw);
    if (code.isEmpty || _asking) return;
    final now = DateTime.now();
    if (code == _lastCode && now.difference(_lastCodeAt) < const Duration(seconds: 3)) return;
    _lastCode = code;
    _lastCodeAt = now;
    _find(code);
  }

  /// Procura o código entre os produtos desta contagem (código de barras ou código do produto).
  Future<void> _find(String raw) async {
    final code = cleanBarcode(raw);
    _code.clear();
    if (code.isEmpty || _asking) return;
    final matches = [
      for (final item in _items)
        if ((item['barcodes'] as List).contains(code) || '${item['code']}' == code) item,
    ];
    if (matches.isEmpty) {
      HapticFeedback.heavyImpact();
      setState(() {
        _failure = null;
        _message = 'O código $code não é de um produto desta contagem.';
      });
      _focus.requestFocus();
      return;
    }
    await _ask(matches.first);
  }

  Future<void> _ask(Map<String, dynamic> item) async {
    if (_asking) return;
    _asking = true;
    HapticFeedback.mediumImpact();
    final quantity = await showDialog<num>(context: context, builder: (_) => _QuantityDialog(item: item));
    _asking = false;
    if (!mounted) return;
    if (quantity == null) {
      _focus.requestFocus();
      return;
    }
    setState(() {
      _failure = null;
      _message = null;
    });
    try {
      final result = await controller.call((token) => controller.api.setSampleCountItem(token, itemId: item['id'] as String, quantity: quantity));
      if (!mounted) return;
      setState(() {
        item['countedQuantity'] = quantity;
        _message = '${item['name']}: ${units(quantity)} contado.';
        _done = result['done'] == true;
        if (_done) _camera = false;
      });
    } on AppFailure catch (failure) {
      if (!mounted) return;
      setState(() => _failure = failure);
    }
    if (mounted && !_done) _focus.requestFocus();
  }

  Widget _tile(Map<String, dynamic> item) {
    final counted = item['countedQuantity'] as num?;
    return ListTile(
      key: Key('count-item-${item['id']}'),
      dense: true,
      contentPadding: EdgeInsets.zero,
      leading: Icon(counted == null ? Icons.radio_button_unchecked : Icons.check_circle, color: counted == null ? null : Colors.green),
      title: Text(item['name'] as String),
      subtitle: Text('Código ${item['code']}${(item['barcodes'] as List).isEmpty ? '' : ' · ${(item['barcodes'] as List).first}'}'),
      trailing: Text(counted == null ? 'Contar' : units(counted), style: Theme.of(context).textTheme.titleMedium),
      onTap: () => _ask(item),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final failure = _failure;
    final message = _message;
    final pending = [for (final item in _items) if (item['countedQuantity'] == null) item];
    final counted = [for (final item in _items) if (item['countedQuantity'] != null) item];
    return Scaffold(
      appBar: AppBar(title: Text(widget.count['name'] as String)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('${widget.count['branchName']} · ${_progress(_items)}', key: const Key('count-progress'), style: theme.textTheme.titleMedium),
            const SizedBox(height: 12),
            if (_camera)
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(key: const Key('count-camera'), height: 160, child: controller.scanner(context, _scanned)),
              ),
            if (_camera) const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('count-code'),
                    controller: _code,
                    focusNode: _focus,
                    autofocus: true,
                    // Sem teclado na tela até a pessoa pedir: o leitor digita sozinho e manda o Enter.
                    keyboardType: _keyboard ? TextInputType.number : TextInputType.none,
                    textInputAction: TextInputAction.done,
                    inputFormatters: [LengthLimitingTextInputFormatter(40)],
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: 'Código de barras',
                      suffixIcon: IconButton(
                        key: const Key('count-keyboard'),
                        tooltip: _keyboard ? 'Esconder o teclado' : 'Abrir o teclado numérico',
                        onPressed: _toggleKeyboard,
                        icon: Icon(_keyboard ? Icons.keyboard_hide_outlined : Icons.dialpad),
                      ),
                    ),
                    onSubmitted: _find,
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  key: const Key('count-scan'),
                  tooltip: _camera ? 'Fechar a câmera' : 'Ler com a câmera',
                  onPressed: () => setState(() => _camera = !_camera),
                  icon: Icon(_camera ? Icons.videocam_off_outlined : Icons.qr_code_scanner),
                ),
              ],
            ),
            if (message != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(message, key: const Key('count-message'))),
            if (failure != null) FailureBox(failure: failure),
            if (_done)
              Card(
                key: const Key('count-done'),
                color: theme.colorScheme.primaryContainer,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    'Contagem concluída e enviada para a conferência. Você ainda pode corrigir um item tocando nele.',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
              ),
            const SizedBox(height: 16),
            if (pending.isNotEmpty) Text('Faltam contar', style: theme.textTheme.titleMedium),
            for (final item in pending) _tile(item),
            if (counted.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('Já contados', style: theme.textTheme.titleMedium),
            ],
            for (final item in counted) _tile(item),
          ],
        ),
      ),
    );
  }
}

/// Quantidade contada do produto, com o teclado numérico.
class _QuantityDialog extends StatefulWidget {
  const _QuantityDialog({required this.item});

  final Map<String, dynamic> item;

  @override
  State<_QuantityDialog> createState() => _QuantityDialogState();
}

class _QuantityDialogState extends State<_QuantityDialog> {
  final _text = TextEditingController();

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final quantity = parseQuantity(_text.text);
    final before = widget.item['countedQuantity'] as num?;
    return AlertDialog(
      title: Text(widget.item['name'] as String),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(before == null ? 'Quantos há na prateleira e no estoque da loja?' : 'Você já contou ${units(before)}. Informe a quantidade certa.'),
          const SizedBox(height: 12),
          TextField(
            key: const Key('count-quantity'),
            controller: _text,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [FilteringTextInputFormatter.allow(RegExp('[0-9.,]')), LengthLimitingTextInputFormatter(11)],
            decoration: const InputDecoration(border: OutlineInputBorder(), labelText: 'Quantidade contada'),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) {
              final value = parseQuantity(_text.text);
              if (value != null) Navigator.pop(context, value);
            },
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Voltar')),
        FilledButton(
          key: const Key('count-quantity-ok'),
          onPressed: quantity == null ? null : () => Navigator.pop(context, quantity),
          child: const Text('Confirmar'),
        ),
      ],
    );
  }
}
