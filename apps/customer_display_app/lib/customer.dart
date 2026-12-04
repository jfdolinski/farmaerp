import 'dart:async';

import 'package:customer_display/customer_display.dart';
import 'package:flutter/material.dart';

import 'errors.dart';
import 'format.dart';
import 'screens.dart';

enum _Panel { none, cpf, document, pin, newPin, balances, saved }

/// O que o cliente faz no tablet: pôr o CPF na nota, informar o CPF, ver os saldos com o PIN e criar o PIN. Tudo fica só
/// na memória e some sozinho: parado, com outro cliente, no fim da venda ou sem conexão.
class CustomerLayer extends StatefulWidget {
  const CustomerLayer({super.key, required this.session, required this.state, required this.builder});

  final DisplaySession session;
  final DisplayState state;

  /// A tela, com o botão do cliente (null sem nenhum).
  final Widget Function(Widget? bar) builder;

  @override
  State<CustomerLayer> createState() => _CustomerLayerState();
}

class _CustomerLayerState extends State<CustomerLayer> {
  static const _idle = Duration(seconds: 30);
  static const _newPinIdle = Duration(seconds: 60);
  static const _answer = Duration(seconds: 20);

  _Panel _panel = _Panel.none;
  String _digits = '';

  /// Primeira digitação do PIN novo, à espera da segunda.
  String? _first;
  bool _sending = false;
  String? _error;
  DisplayBalances? _balances;
  Timer? _idleTimer;
  Timer? _answerTimer;

  /// O teclado do CPF na nota abriu porque o caixa perguntou: "Cancelar" vira "Não quero".
  bool _asked = false;

  @override
  void initState() {
    super.initState();
    widget.session.onReply = _onReply;
    if (widget.state.step == CustomerStep.newPin) {
      _open(_Panel.newPin);
    } else if (widget.state.askInvoiceDocument) {
      _openAsked();
    }
  }

  @override
  void dispose() {
    widget.session.onReply = null;
    _idleTimer?.cancel();
    _answerTimer?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(CustomerLayer old) {
    super.didUpdateWidget(old);
    final state = widget.state;
    if (state.customerRef != old.state.customerRef || state.phase == DisplayPhase.done) _clear();
    if (_panel == _Panel.cpf && !state.canIdentify && state.step != CustomerStep.waiting) _clear();
    if (_panel == _Panel.document && (!state.canInvoiceDocument || (_asked && !state.askInvoiceDocument))) _clear();
    if (state.step == CustomerStep.newPin) {
      if (old.state.step != CustomerStep.newPin) _open(_Panel.newPin);
    } else if (_panel == _Panel.newPin) {
      _clear();
    } else if (state.askInvoiceDocument && !old.state.askInvoiceDocument && _panel != _Panel.balances) {
      // O caixa foi para o pagamento: o tablet pergunta junto.
      _openAsked();
    }
  }

  void _openAsked() {
    _open(_Panel.document);
    _asked = true;
  }

  void _clear() {
    _idleTimer?.cancel();
    _answerTimer?.cancel();
    _panel = _Panel.none;
    _digits = '';
    _first = null;
    _sending = false;
    _error = null;
    _balances = null;
    _asked = false;
  }

  void _open(_Panel panel) {
    _clear();
    _panel = panel;
    _touch();
  }

  void _touch() {
    _idleTimer?.cancel();
    _idleTimer = Timer(_panel == _Panel.newPin ? _newPinIdle : _idle, _close);
  }

  void _close() {
    if (!mounted) return;
    // Sem isto o caixa continuaria esperando um PIN que não vem.
    if (_panel == _Panel.newPin) unawaited(_send({'t': 'cancel'}));
    setState(_clear);
  }

  /// "Não quero" CPF na nota: o caixa segue sem perguntar de novo.
  void _refuseDocument() {
    unawaited(_send({'t': 'noDocument'}));
    setState(_clear);
  }

  Future<bool> _send(Map<String, Object?> message) async {
    try {
      await widget.session.send(message);
      return true;
    } catch (_) {
      return false;
    }
  }

  void _fail(DisplayError error) => _failText('${error.message} ${error.action}');

  void _failText(String text) => setState(() {
    _answerTimer?.cancel();
    _sending = false;
    _digits = '';
    _first = null;
    _error = text;
  });

  void _type(String digit) {
    final limit = switch (_panel) {
      _Panel.cpf => 11,
      _Panel.document => 14,
      _ => 6,
    };
    if (_sending || _digits.length >= limit) return;
    _touch();
    setState(() {
      _error = null;
      _digits += digit;
    });
  }

  void _erase() {
    if (_sending || _digits.isEmpty) return;
    _touch();
    setState(() => _digits = _digits.substring(0, _digits.length - 1));
  }

  bool get _ready =>
      !_sending &&
      switch (_panel) {
        _Panel.cpf => _digits.length == 11,
        _Panel.document => _digits.length == 11 || _digits.length == 14,
        _ => _digits.length >= 4,
      };

  Future<void> _confirm() async {
    if (!_ready) return;
    _touch();
    final panel = _panel;
    if (panel == _Panel.cpf) {
      if (!isCpf(_digits)) return _fail(DisplayError.cpf);
      final cpf = _digits;
      setState(_clear);
      await _send({'t': 'cpf', 'cpf': cpf});
      return;
    }
    if (panel == _Panel.document) {
      if (!(_digits.length == 11 ? isCpf(_digits) : isCnpj(_digits))) return _fail(DisplayError.cpf);
      final document = _digits;
      setState(_clear);
      await _send({'t': 'document', 'document': document});
      return;
    }
    if (panel == _Panel.newPin) {
      if (_first == null) {
        setState(() {
          _first = _digits;
          _digits = '';
        });
        return;
      }
      if (_first != _digits) return _fail(DisplayError.pinsDiffer);
    }
    final pin = _digits;
    setState(() {
      _sending = true;
      _digits = '';
      _first = null;
    });
    _answerTimer = Timer(_answer, () {
      if (mounted && _sending) _fail(DisplayError.offline);
    });
    final sent = await _send({'t': panel == _Panel.newPin ? 'newPin' : 'pin', 'pin': pin, 'ref': widget.state.customerRef});
    if (!sent && mounted && _sending) _fail(DisplayError.offline);
  }

  void _onReply(Map<String, dynamic> message) {
    if (!mounted || message['ref'] != widget.state.customerRef) return;
    switch (message['t']) {
      // Só se o cliente ainda está esperando: saldo que chega depois não aparece sozinho.
      case 'balances' when _panel == _Panel.pin && _sending && message['data'] is Map<String, dynamic>:
        setState(() {
          _open(_Panel.balances);
          _balances = DisplayBalances.fromJson(message['data'] as Map<String, dynamic>);
        });
      case 'pinSaved':
        setState(() => _open(_Panel.saved));
      case 'fail' when _sending:
        _failText('${message['message'] ?? ''} ${message['action'] ?? ''}'.trim());
    }
  }

  /// Montado uma vez só: digitar redesenha apenas os números e o Confirmar.
  late final Widget _keypad = RepaintBoundary(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final row in const ['123', '456', '789'])
          Row(children: [for (final digit in row.split('')) Expanded(child: _Digit(label: digit, onPressed: () => _type(digit)))]),
        Row(
          children: [
            Expanded(child: _Digit(label: '⌫', id: 'erase', onPressed: _erase)),
            Expanded(child: _Digit(label: '0', onPressed: () => _type('0'))),
            const Expanded(child: SizedBox()),
          ],
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final bar = _bar();
    if (_panel == _Panel.none) return widget.builder(bar);
    return ColoredBox(
      color: Tones.paper,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: _content()),
          ),
        ),
      ),
    );
  }

  Widget? _bar() {
    final state = widget.state;
    if (state.phase == DisplayPhase.done) return null;
    final text = switch (state.step) {
      CustomerStep.waiting when state.invoiceDocument.isNotEmpty => 'CPF na nota: ${state.invoiceDocument}. Aguarde o operador.',
      CustomerStep.waiting => 'Aguarde: o operador vai confirmar seu CPF.',
      CustomerStep.refused => 'O operador não confirmou o CPF. Fale com o operador do caixa.',
      CustomerStep.notFound => 'CPF sem cadastro. Fale com o operador do caixa.',
      CustomerStep.offline => 'Não foi possível consultar agora. Fale com o operador do caixa.',
      _ when state.invoiceDocument.isNotEmpty =>
        state.customer.isEmpty ? 'CPF na nota: ${state.invoiceDocument}' : 'Olá, ${state.customer} · CPF na nota: ${state.invoiceDocument}',
      _ => state.customer.isEmpty ? null : 'Olá, ${state.customer}',
    };
    final (String, Key, VoidCallback)? button;
    if (state.step == CustomerStep.waiting) {
      button = ('Cancelar', const Key('customer-cancel'), () => unawaited(_send({'t': 'cancel'})));
    } else if (state.customerRef.isNotEmpty) {
      button = ('Ver meus saldos', const Key('customer-balances'), () => setState(() => _open(_Panel.pin)));
    } else if (state.canInvoiceDocument && state.invoiceDocument.isEmpty) {
      button = ('CPF na nota', const Key('customer-document'), () => setState(() => _open(_Panel.document)));
    } else if (state.canInvoiceDocument) {
      button = ('Trocar o CPF da nota', const Key('customer-document'), () => setState(() => _open(_Panel.document)));
    } else if (state.canIdentify) {
      button = ('Informar meu CPF', const Key('customer-cpf'), () => setState(() => _open(_Panel.cpf)));
    } else {
      button = null;
    }
    if (text == null && button == null) return null;
    return Container(
      key: const Key('customer-bar'),
      width: double.infinity,
      // A mesma cor da tela; o que se destaca é o botão.
      color: Tones.ink,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      child: Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 24,
        runSpacing: 8,
        children: [
          if (text != null) Text(text, textAlign: TextAlign.center, style: const TextStyle(color: Tones.cream, fontSize: 22, fontWeight: FontWeight.w600)),
          if (button != null) _Action(key: button.$2, label: button.$1, onPressed: button.$3, onDark: true),
        ],
      ),
    );
  }

  List<Widget> _content() {
    final balances = _balances;
    return switch (_panel) {
      _Panel.saved => [
        const _Title('PIN gravado'),
        const _Note('Use este PIN para ver seus saldos aqui.'),
        _Action(key: const Key('customer-close'), label: 'Fechar', onPressed: _close),
      ],
      _Panel.balances when balances != null => [
        _Title('Seus saldos${widget.state.customer.isEmpty ? '' : ', ${widget.state.customer}'}'),
        if (balances.cashbackCents case final cents?) ...[
          _Value('Cashback disponível', money(cents)),
          if (balances.cashbackWaitingCents > 0) _Value('Cashback a liberar', money(balances.cashbackWaitingCents)),
        ],
        if (balances.limitCents case final cents?) ...[
          _Value('Limite do crediário', money(cents)),
          _Value('Limite disponível', money(balances.availableCents)),
          if (balances.installments.isEmpty) const _Note('Nenhuma parcela em aberto.') else const _Note('Parcelas em aberto'),
          for (final item in balances.installments)
            _Value('${date(item.dueDate)}${item.overdue ? ' (vencida)' : ''}', money(item.cents), alert: item.overdue),
        ],
        if (balances.cashbackCents == null && balances.limitCents == null) const _Note('Você não tem cashback nem crediário.'),
        const SizedBox(height: 16),
        _Action(key: const Key('customer-close'), label: 'Fechar', onPressed: _close),
      ],
      _ => [
        _Title(switch (_panel) {
          _Panel.cpf => 'Digite seu CPF',
          _Panel.document => 'CPF na nota?',
          _Panel.newPin => _first == null ? 'Crie seu PIN' : 'Digite o PIN de novo',
          _ => 'Digite seu PIN',
        }),
        if (_panel == _Panel.newPin && _first == null) const _Note('De 4 a 6 números.'),
        if (_panel == _Panel.document) const _Note('Digite seu CPF (ou o CNPJ da empresa) para ele sair na nota.'),
        Text(
          switch (_panel) {
            _Panel.cpf => cpfMask(_digits),
            _Panel.document => documentMask(_digits),
            _ => '●' * _digits.length,
          },
          key: const Key('customer-digits'),
          textAlign: TextAlign.center,
          maxLines: 1,
          style: const TextStyle(color: Tones.ink, fontSize: 34, fontWeight: FontWeight.w600),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_error!, key: const Key('customer-error'), textAlign: TextAlign.center, style: const TextStyle(color: Tones.error, fontSize: 20)),
          ),
        if (_sending) const _Note('Aguarde…'),
        const SizedBox(height: 12),
        _keypad,
        const SizedBox(height: 16),
        _Action(key: const Key('customer-ok'), label: 'Confirmar', onPressed: _ready ? _confirm : null),
        TextButton(
          key: const Key('customer-close'),
          onPressed: _asked ? _refuseDocument : _close,
          child: Text(_asked ? 'Não quero' : 'Cancelar', style: TextStyle(color: Tones.inkSoft, fontSize: 20)),
        ),
      ],
    };
  }
}

class _Title extends StatelessWidget {
  const _Title(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Text(text, textAlign: TextAlign.center, style: const TextStyle(color: Tones.ink, fontSize: 30, fontWeight: FontWeight.w700)),
  );
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Text(text, textAlign: TextAlign.center, style: const TextStyle(color: Tones.inkSoft, fontSize: 20)),
  );
}

class _Value extends StatelessWidget {
  const _Value(this.label, this.value, {this.alert = false});

  final String label;
  final String value;
  final bool alert;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(color: alert ? Tones.error : Tones.ink, fontSize: 22);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(child: Text(label, style: style)),
          const SizedBox(width: 12),
          Flexible(child: FittedBox(fit: BoxFit.scaleDown, child: Text(value, style: style.copyWith(fontWeight: FontWeight.w700)))),
        ],
      ),
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({super.key, required this.label, required this.onPressed, this.onDark = false});

  final String label;
  final VoidCallback? onPressed;
  final bool onDark;

  @override
  Widget build(BuildContext context) => FilledButton(
    style: FilledButton.styleFrom(
      backgroundColor: onDark ? Tones.surface : Tones.ink,
      foregroundColor: onDark ? Tones.ink : Tones.cream,
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
      textStyle: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
    ),
    onPressed: onPressed,
    child: Text(label),
  );
}

/// Tecla que responde ao encostar o dedo, sem esperar soltar nem animação.
class _Digit extends StatefulWidget {
  const _Digit({required this.label, required this.onPressed, this.id});

  final String label;
  final String? id;
  final VoidCallback onPressed;

  @override
  State<_Digit> createState() => _DigitState();
}

class _DigitState extends State<_Digit> {
  bool _down = false;

  void _release(PointerEvent _) {
    // O painel pode ter fechado com o dedo ainda na tela.
    if (mounted) setState(() => _down = false);
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(4),
    child: Semantics(
      button: true,
      label: widget.id == null ? widget.label : 'Apagar',
      onTap: widget.onPressed,
      excludeSemantics: true,
      child: Listener(
        key: Key('digit-${widget.id ?? widget.label}'),
        behavior: HitTestBehavior.opaque,
        onPointerDown: (_) {
          setState(() => _down = true);
          widget.onPressed();
        },
        onPointerUp: _release,
        onPointerCancel: _release,
        child: Container(
          constraints: const BoxConstraints(minHeight: 64),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _down ? Tones.faint : Tones.surface,
            border: Border.all(color: Tones.faint),
            borderRadius: BorderRadius.circular(32),
          ),
          child: Text(widget.label, style: const TextStyle(color: Tones.ink, fontSize: 26, fontWeight: FontWeight.w600)),
        ),
      ),
    ),
  );
}
