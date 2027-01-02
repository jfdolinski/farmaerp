import 'package:flutter/material.dart';

import 'central.dart';
import 'errors.dart';
import 'log.dart';

/// A ligação com o Suri web no painel: ligar, e se os números estão chegando.
class LinkPanel extends StatelessWidget {
  const LinkPanel({super.key, required this.log, required this.central, required this.removed, required this.onLinked});

  final CounterLog log;
  final Central central;

  /// A retaguarda removeu este celular.
  final bool removed;
  final ValueChanged<LinkAnswer> onLinked;

  /// Sem confirmação por este tempo, avisa. O envio é a cada minuto.
  static const _late = Duration(minutes: 5);

  @override
  Widget build(BuildContext context) {
    if (!log.linked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (removed) _ErrorText(CounterError.unlinked),
          FilledButton(
            onPressed: () async {
              final answer = await showDialog<LinkAnswer>(context: context, builder: (_) => _LinkDialog(central));
              if (answer != null) onLinked(answer);
            },
            child: const Text('Ligar ao Suri web'),
          ),
        ],
      );
    }
    final sent = log.sentAt;
    String two(int value) => value.toString().padLeft(2, '0');
    final late = sent != null && DateTime.now().difference(sent) > _late;
    return Text(
      '${late ? '⚠ Sem enviar' : 'Ligado ao Suri web'}: ${log.name}, ${log.branch}\n'
      '${sent == null ? 'Enviando os primeiros números...' : 'Último envio às ${two(sent.hour)}:${two(sent.minute)}'}'
      '${late ? '. Os números estão guardados e vão quando a internet voltar.' : ''}',
      textAlign: TextAlign.center,
    );
  }
}

class _LinkDialog extends StatefulWidget {
  const _LinkDialog(this.central);

  final Central central;

  @override
  State<_LinkDialog> createState() => _LinkDialogState();
}

class _LinkDialogState extends State<_LinkDialog> {
  final _code = TextEditingController();
  bool _busy = false;
  CounterError? _error;

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  Future<void> _link() async {
    if (_busy || _code.text.trim().isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final answer = await widget.central.link(_code.text.trim());
    if (!mounted) return;
    if (answer.problem == null) return Navigator.pop(context, answer);
    setState(() {
      _busy = false;
      _error = answer.problem == LinkProblem.code ? CounterError.linkCode : CounterError.connection;
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Ligar ao Suri web'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'No Suri web, abra Terminais › Situação › Suri Contador, gere o código e digite aqui. Só os números vão: a imagem não sai deste celular.',
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _code,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(labelText: 'Código', hintText: 'K7M2-XQ9P'),
            onSubmitted: (_) => _link(),
          ),
          if (_error case final error?) _ErrorText(error),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
      FilledButton(onPressed: _busy ? null : _link, child: Text(_busy ? 'Ligando...' : 'Ligar')),
    ],
  );
}

class _ErrorText extends StatelessWidget {
  const _ErrorText(this.error);

  final CounterError error;

  @override
  Widget build(BuildContext context) =>
      Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text('⚠ ${error.message} ${error.action} (${error.code})'));
}
