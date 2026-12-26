import 'dart:async';

import 'package:flutter/material.dart';

import 'app.dart';
import 'errors.dart';
import 'format.dart';
import 'reason_field.dart';
import 'screens.dart';

/// Tempo que resta até [expiresAt], como "4:32"; vencido vira "0:00".
String timeLeft(String? expiresAt, DateTime now) {
  final end = DateTime.tryParse(expiresAt ?? '');
  if (end == null) return '';
  final seconds = end.difference(now).inSeconds.clamp(0, 3600);
  return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

/// "Desconto na venda: 30%" ou "Sangria: R$ 500,00"; vazio quando o pedido não tem valor.
String releaseValue(Map<String, dynamic> request) {
  final value = request['value'] as num?;
  if (value == null) return '';
  final text = request['unit'] == 'percent' ? percent(value) : money(value);
  final name = request['limitName'] as String?;
  return name == null ? text : '$name: $text';
}

const _statusLabels = {
  'approved': 'Aprovado',
  'denied': 'Recusado',
  'used': 'Aprovado e usado',
  'expired': 'Venceu',
  'canceled': 'Cancelado pelo caixa',
};

/// Pedidos de liberação do caixa: os que aguardam a resposta desta pessoa e os respondidos
/// recentes. Quem pode responder o quê é decidido pela central; a lista se atualiza sozinha.
class ReleasesScreen extends StatefulWidget {
  const ReleasesScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<ReleasesScreen> createState() => _ReleasesScreenState();
}

class _ReleasesScreenState extends State<ReleasesScreen> {
  Timer? _clock;
  String? _answering;

  AppController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    // O tempo que resta de cada pedido anda de segundo em segundo.
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && controller.pendingReleases.isNotEmpty) setState(() {});
    });
    unawaited(controller.refreshReleases());
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  void _say(String text) {
    if (!mounted) return;
    // O aviso novo entra no lugar do anterior, sem fila.
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _showFailure(AppFailure failure) async {
    if (!mounted || failure.sessionExpired || failure.mustChangePassword) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        content: FailureBox(failure: failure),
        contentPadding: const EdgeInsets.all(12),
        actions: [TextButton(key: const Key('failure-close'), onPressed: () => Navigator.pop(context), child: const Text('Fechar'))],
      ),
    );
  }

  Future<void> _enable() async {
    final password = await showDialog<String>(
      context: context,
      builder: (_) => const _PasswordDialog(
        title: 'Liberar com a digital ou o rosto',
        text: 'Confirme a sua senha para autorizar este aparelho. Depois, as liberações passam a pedir só a digital ou o rosto.',
        action: 'Autorizar',
      ),
    );
    if (password == null) return;
    try {
      await controller.enableBiometrics(password);
      _say('Aparelho autorizado.');
    } on AppFailure catch (failure) {
      await _showFailure(failure);
    }
  }

  Future<void> _disable() async {
    try {
      await controller.disableBiometrics();
      _say('Aparelho removido. As liberações voltam a pedir a senha.');
    } on AppFailure catch (failure) {
      await _showFailure(failure);
    }
  }

  Future<void> _answer(Map<String, dynamic> request, bool approve) async {
    if (_answering != null) return;
    final id = request['id'] as String;
    String? reason;
    if (!approve) {
      reason = await showDialog<String>(context: context, builder: (_) => _ReasonDialog(app: controller));
      if (reason == null) return;
    }
    setState(() => _answering = id);
    try {
      var usePassword = controller.device == null;
      if (!usePassword) {
        try {
          await controller.answerRelease(id, approve: approve, reason: reason);
        } on AppFailure catch (failure) {
          // Sem biometria, não reconhecido ou aparelho que deixou de valer: a senha resolve.
          const fallback = {'FA544', 'FA546', 'FA547'};
          if (!fallback.contains(failure.code)) rethrow;
          _say(failure.message);
          usePassword = true;
        }
      }
      if (usePassword) {
        if (!mounted) return;
        final password = await showDialog<String>(
          context: context,
          builder: (_) => _PasswordDialog(
            title: approve ? 'Aprovar a liberação' : 'Recusar o pedido',
            text: 'Confirme a sua senha.',
            action: approve ? 'Aprovar' : 'Recusar',
          ),
        );
        if (password == null) return;
        await controller.answerRelease(id, approve: approve, reason: reason, password: password);
      }
      _say(approve ? 'Liberação aprovada.' : 'Pedido recusado.');
    } on AppFailure catch (failure) {
      await _showFailure(failure);
      // O pedido pode ter vencido ou sido respondido por outra pessoa: a lista se acerta.
      unawaited(controller.refreshReleases());
    } finally {
      if (mounted) setState(() => _answering = null);
    }
  }

  Widget _biometricsCard() {
    final active = controller.device != null;
    return Card(
      child: ListTile(
        leading: Icon(Icons.fingerprint, color: active ? suriOrange : null),
        title: Text(active ? 'Digital ou rosto ativos neste aparelho' : 'Liberar com a digital ou o rosto', key: const Key('biometric-status')),
        subtitle: Text(active ? 'As liberações pedem a digital ou o rosto no lugar da senha.' : 'Hoje as liberações pedem a sua senha.'),
        trailing: active
            ? TextButton(key: const Key('biometric-disable'), onPressed: _disable, child: const Text('Remover'))
            : TextButton(key: const Key('biometric-enable'), onPressed: _enable, child: const Text('Ativar')),
      ),
    );
  }

  Widget _pendingCard(Map<String, dynamic> request) {
    final theme = Theme.of(context);
    final id = request['id'] as String;
    final covers = request['coversLimit'] != false;
    final value = releaseValue(request);
    final busy = _answering != null;
    return Card(
      key: Key('release-$id'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(child: Text(request['operation'] as String? ?? '', style: theme.textTheme.titleMedium)),
                Text(timeLeft(request['expiresAt'] as String?, DateTime.now()), key: Key('release-left-$id'), style: theme.textTheme.titleMedium),
              ],
            ),
            const SizedBox(height: 4),
            Text(request['description'] as String? ?? ''),
            if (value.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 4), child: Text(value, style: const TextStyle(fontWeight: FontWeight.bold))),
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('${request['requesterName']} · ${request['branchName']} · ${request['terminalName']}', style: theme.textTheme.bodySmall),
            ),
            if (!covers)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text('O seu limite não cobre este valor. Você pode recusar.', key: Key('release-limit-$id'), style: TextStyle(color: theme.colorScheme.error)),
              ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(key: Key('release-deny-$id'), onPressed: busy ? null : () => _answer(request, false), child: const Text('Recusar')),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: Key('release-approve-$id'),
                    onPressed: busy || !covers ? null : () => _answer(request, true),
                    child: Text(_answering == id ? 'Enviando...' : 'Aprovar'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _recentTile(Map<String, dynamic> request) {
    final status = _statusLabels[request['status']] ?? '';
    final who = request['answeredByName'] as String?;
    final reason = request['reason'] as String?;
    final when = request['answeredAt'] as String?;
    return Card(
      child: ListTile(
        title: Text('${request['operation']} · $status'),
        subtitle: Text([
          request['description'] as String? ?? '',
          '${request['requesterName']} · ${request['branchName']}',
          if (who != null) 'Respondido por $who${when == null ? '' : ' em ${dayTime(when)}'}',
          if (reason != null && reason.isNotEmpty) 'Motivo: $reason',
        ].join('\n')),
        isThreeLine: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Liberações')),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            final pending = controller.pendingReleases;
            final recent = controller.recentReleases;
            final failure = controller.releasesFailure;
            return RefreshIndicator(
              onRefresh: controller.refreshReleases,
              child: ListView(
                padding: const EdgeInsets.all(16),
                physics: const AlwaysScrollableScrollPhysics(),
                children: [
                  _biometricsCard(),
                  const SizedBox(height: 16),
                  if (failure != null) ...[FailureBox(failure: failure, retry: controller.refreshReleases), const SizedBox(height: 16)],
                  if (!controller.releasesLoaded && failure == null)
                    const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator())),
                  if (controller.releasesLoaded) ...[
                    Text('Aguardando a sua resposta', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 8),
                    if (pending.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Text('Nenhum pedido aguardando. Esta tela se atualiza sozinha.', key: Key('releases-empty')),
                      ),
                    for (final request in pending) ...[_pendingCard(request), const SizedBox(height: 12)],
                    if (recent.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text('Respondidos nos últimos 7 dias', style: theme.textTheme.titleMedium),
                      const SizedBox(height: 8),
                      for (final request in recent) ...[_recentTile(request), const SizedBox(height: 8)],
                    ],
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Pede a senha de quem está no app. Fecha devolvendo a senha, ou null se a pessoa desistiu.
class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.title, required this.text, required this.action});

  final String title;
  final String text;
  final String action;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _password = TextEditingController();

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _submit() {
    if (_password.text.isNotEmpty) Navigator.pop(context, _password.text);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.text),
          const SizedBox(height: 12),
          TextField(
            key: const Key('confirm-password'),
            controller: _password,
            obscureText: true,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Senha'),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(key: const Key('confirm-cancel'), onPressed: () => Navigator.pop(context), child: const Text('Voltar')),
        FilledButton(key: const Key('confirm-submit'), onPressed: _submit, child: Text(widget.action)),
      ],
    );
  }
}

/// Motivo da recusa (obrigatório): é o que o caixa vê.
class _ReasonDialog extends StatefulWidget {
  const _ReasonDialog({required this.app});

  final AppController app;

  @override
  State<_ReasonDialog> createState() => _ReasonDialogState();
}

class _ReasonDialogState extends State<_ReasonDialog> {
  final _reason = TextEditingController();
  bool _missing = false;

  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _reason.text.trim();
    if (text.isEmpty) return setState(() => _missing = true);
    Navigator.pop(context, text);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Recusar o pedido'),
      content: ReasonField(
        app: widget.app,
        place: 'release.deny',
        fieldKey: const Key('deny-reason'),
        controller: _reason,
        errorText: _missing ? 'Diga o motivo: é o que o caixa vai ver.' : null,
      ),
      actions: [
        TextButton(key: const Key('deny-cancel'), onPressed: () => Navigator.pop(context), child: const Text('Voltar')),
        FilledButton(key: const Key('deny-submit'), onPressed: _submit, child: const Text('Continuar')),
      ],
    );
  }
}
