import 'dart:async';

import 'package:flutter/material.dart' hide Text, TextField, InputDecoration;
import 'package:uuid/uuid.dart';

import '../core/error_display.dart';
import '../ui/caps.dart';
import '../ui/pdv_window.dart';
import '../local/local_database.dart';
import 'pos_controller.dart';

/// O que vai no pedido de liberação à distância: a permissão que quem libera precisa ter, o resumo
/// (sem dado de cliente) e, quando a operação tem teto por perfil, o tipo de limite e o valor.
typedef RemoteReleaseAsk = ({String permission, String description, String? limitType, double? value});

/// De quanto em quanto tempo o caixa consulta a central enquanto espera (os testes encurtam).
Duration remoteReleasePollInterval = const Duration(seconds: 2);

/// Resumo do pedido no tamanho que a central aceita.
String releaseSummary(String text) => text.length <= 200 ? text : '${text.substring(0, 199)}…';

/// Prazo do pedido na central.
const _validity = Duration(minutes: 5);

/// Botão "Pedir liberação à distância" das janelas que pedem supervisor. [ask] monta o pedido na
/// hora do toque (null: falta algo na janela e ela mesma avisa). Aprovado, quem liberou fica
/// guardado no controller para a próxima conferência de supervisor e [onApproved] segue a operação.
class RemoteReleaseButton extends StatelessWidget {
  const RemoteReleaseButton({super.key, required this.controller, required this.ask, required this.onApproved});

  final PosController controller;
  final RemoteReleaseAsk? Function() ask;
  final Future<void> Function() onApproved;

  @override
  Widget build(BuildContext context) {
    if (!controller.canRequestRemoteRelease) return const SizedBox.shrink();
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        key: const Key('remote-release'),
        icon: const Icon(Icons.phonelink_ring),
        label: const Text('Pedir liberação à distância'),
        onPressed: () async {
          final request = ask();
          if (request == null) return;
          final supervisor = await showDialog<LocalUser>(
            context: context,
            routeSettings: const RouteSettings(name: 'liberacao-distancia'),
            barrierDismissible: false,
            builder: (_) => _RemoteReleaseDialog(controller: controller, ask: request),
          );
          if (supervisor == null) return;
          controller.useRemoteRelease(supervisor);
          try {
            await onApproved();
          } finally {
            // Se a operação não chegou a conferir o supervisor, a liberação não fica para outra.
            controller.useRemoteRelease(null);
          }
        },
      ),
    );
  }
}

/// Manda o pedido e espera a resposta: consulta a central até aprovar, recusar ou vencer.
/// Fecha devolvendo quem liberou; "Desistir" cancela o pedido.
class _RemoteReleaseDialog extends StatefulWidget {
  const _RemoteReleaseDialog({required this.controller, required this.ask});

  final PosController controller;
  final RemoteReleaseAsk ask;

  @override
  State<_RemoteReleaseDialog> createState() => _RemoteReleaseDialogState();
}

class _RemoteReleaseDialogState extends State<_RemoteReleaseDialog> {
  final _id = const Uuid().v7();
  final _startedAt = DateTime.now();
  Timer? _poll;
  Timer? _clock;
  bool _sent = false;
  bool _checking = false;
  bool _finished = false;
  // Fim da espera sem liberação: recusado, vencido ou erro.
  String? _outcome;

  @override
  void initState() {
    super.initState();
    _send();
  }

  @override
  void dispose() {
    _poll?.cancel();
    _clock?.cancel();
    // Fechou sem resposta (Desistir ou a janela caiu): o pedido não fica na fila do gerente.
    if (_sent && !_finished) unawaited(widget.controller.remoteReleaseRequest('/$_id/cancel', {}));
    super.dispose();
  }

  int get _secondsLeft => (_validity - DateTime.now().difference(_startedAt)).inSeconds.clamp(0, _validity.inSeconds);

  void _stop(String outcome) {
    _poll?.cancel();
    _clock?.cancel();
    _finished = true;
    if (mounted) setState(() => _outcome = outcome);
  }

  void _fail(String code) {
    final notice = ErrorDisplay.fromCode(code);
    _stop('${notice.message} ${notice.action}');
  }

  Future<void> _send() async {
    final ask = widget.ask;
    final result = await widget.controller.remoteReleaseRequest('', {
      'id': _id,
      'permission': ask.permission,
      'description': ask.description,
      'limitType': ask.limitType,
      'value': ask.value,
    });
    if (!mounted) return;
    if (result.code != null) return _fail(result.code!);
    _sent = true;
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    _poll = Timer.periodic(remoteReleasePollInterval, (_) => _check());
    setState(() {});
  }

  Future<void> _check() async {
    if (_checking || _finished) return;
    _checking = true;
    try {
      final result = await widget.controller.remoteReleaseRequest('/$_id');
      if (!mounted || _finished) return;
      // Uma consulta que falhou (a internet oscilou) não derruba a espera: a próxima tenta de novo.
      final data = result.data;
      if (data == null) return;
      switch (data['status']) {
        case 'approved':
          await _use();
        case 'denied':
          final who = data['answeredByName'] as String?;
          final reason = data['reason'] as String?;
          _stop('Pedido recusado${who == null ? '' : ' por $who'}${reason == null || reason.isEmpty ? '.' : ': $reason'}');
        case 'expired' || 'canceled' || 'used':
          _fail('FA535');
      }
    } finally {
      _checking = false;
    }
  }

  /// Aprovado: marca como usado na central (vale uma vez) e devolve quem liberou.
  Future<void> _use() async {
    _poll?.cancel();
    final result = await widget.controller.remoteReleaseRequest('/$_id/consume', {});
    if (!mounted) return;
    if (result.code != null) return _fail(result.code!);
    final released = result.data?['releasedBy'];
    final id = released is Map ? released['id'] as String? : null;
    final supervisor = id == null ? null : widget.controller.remoteReleaser(id);
    if (supervisor == null) return _fail('FA542');
    _finished = true;
    Navigator.pop(context, supervisor);
  }

  @override
  Widget build(BuildContext context) {
    final left = _secondsLeft;
    final outcome = _outcome;
    return PdvWindow(
      size: PdvWindowSize.compact,
      title: 'Liberação à distância',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 10,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.ask.description, key: const Key('remote-release-description')),
          if (outcome != null)
            Text(outcome, key: const Key('remote-release-outcome'), style: const TextStyle(fontWeight: FontWeight.bold))
          else ...[
            const LinearProgressIndicator(),
            Text(
              _sent
                  ? 'Aguardando a liberação de quem tem a permissão. O pedido vale por mais '
                      '${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')}.'
                  : 'Enviando o pedido...',
              key: const Key('remote-release-waiting'),
            ),
          ],
        ],
      ),
      actions: [
        FilledButton(
          key: const Key('remote-release-close'),
          autofocus: true,
          onPressed: () => Navigator.pop(context),
          child: Text(outcome == null ? 'Desistir' : 'Voltar'),
        ),
      ],
    );
  }
}
