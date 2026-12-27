import '../core/local_logger.dart';
import '../core/server_clock.dart';
import '../local/local_database.dart';
import 'nfce_credentials.dart';
import 'sefaz.dart';

/// Situação das notas em contingência, para a barra do caixa: [warning] passou da metade do prazo
/// da filial; [overdue] passou do prazo.
class NfceContingencyAlert {
  const NfceContingencyAlert({required this.count, required this.oldestHours, required this.warning, required this.overdue});

  final int count;
  final int oldestHours;
  final bool warning;
  final bool overdue;

  String get text => overdue
      ? 'NFC-e em contingência há $oldestHours h: prazo vencido. Verifique a internet do caixa.'
      : 'NFC-e em contingência: $count (a mais antiga há $oldestHours h)';
}

/// Prazo da contingência da filial (padrão 24 horas).
Duration contingencyLimitOf(LocalDatabase database) =>
    Duration(hours: (((database.fiscal?['nfce'] as Map?)?['contingency_hours'] as num?) ?? 24).toInt());

/// Alerta das notas em contingência. Null quando não há nenhuma.
NfceContingencyAlert? nfceContingencyAlert(LocalDatabase database, DateTime now, {required Duration limit}) {
  final pending = database.nfceContingency();
  final oldest = pending.oldest;
  if (pending.count == 0 || oldest == null) return null;
  final age = now.difference(oldest);
  return NfceContingencyAlert(
    count: pending.count,
    oldestHours: age.inHours,
    warning: age * 2 >= limit,
    overdue: age >= limit,
  );
}

/// Transmite as notas em contingência (e as que ficaram pendentes sem resposta) quando a Sefaz
/// volta a responder. Roda depois de cada sincronização; uma rodada por vez. Vale também para a
/// NF-e de venda (modelo 55) que ficou pendente, nos endereços da NF-e.
class NfceRetransmitter {
  NfceRetransmitter({
    required this.database,
    required this.credentials,
    required this.sefaz,
    required this.terminalId,
    this.logger,
    this.onNfeAuthorized,
    DateTime Function()? clock,
  }) : _clock = clock ?? pdvNow;

  /// NF-e de venda autorizada depois: o caixa imprime o DANFE A4.
  final Future<void> Function(LocalNfce nfe)? onNfeAuthorized;

  final LocalDatabase database;
  final NfceCredentialService credentials;
  final SefazClient sefaz;
  final String? Function() terminalId;
  final LocalLogger? logger;
  final DateTime Function() _clock;
  bool _running = false;

  /// Devolve quantas notas tiveram resposta da Sefaz nesta rodada.
  Future<int> tick() async {
    if (_running) return 0;
    final waiting = database.nfceToTransmit();
    final terminal = terminalId();
    final uf = (database.fiscal?['branch'] as Map?)?['state'] as String?;
    if (waiting.isEmpty || terminal == null || uf == null) return 0;
    _running = true;
    var answered = 0;
    try {
      final NfceCredentials? opened;
      try {
        opened = await credentials.credentials(terminalId: terminal);
      } on NfceCredentialException {
        return 0;
      }
      if (opened == null) return 0;
      for (final nfce in waiting) {
        final signed = nfce.xml;
        // Primeiro consulta: a nota pode já estar na Sefaz (resposta perdida, ou a central
        // reenviou) ou ter sido cancelada pela retaguarda. Só envia o que a Sefaz não tem.
        final model = nfce.model;
        var result = await sefaz.consult(
          accessKey: nfce.accessKey, signedNfe: signed, uf: uf, environment: nfce.environment, credentials: opened, model: model, emissionType: nfce.isNfe ? nfce.emissionType : 1,
        );
        if (result is SefazNotFound) {
          result = await sefaz.authorize(signedNfe: signed, uf: uf, environment: nfce.environment, credentials: opened, model: model, emissionType: nfce.isNfe ? nfce.emissionType : 1);
          if (result is SefazDuplicate) {
            result = await sefaz.consult(
              accessKey: nfce.accessKey, signedNfe: signed, uf: uf, environment: nfce.environment, credentials: opened, model: model, emissionType: nfce.isNfe ? nfce.emissionType : 1,
            );
          }
        }
        final now = _clock();
        switch (result) {
          case SefazAuthorized():
            final authorized = nfce.copyWith(
              status: 'authorized',
              protocol: result.protocol,
              statusCode: result.statusCode,
              reason: result.reason,
              xml: result.procXml,
              authorizedAt: result.authorizedAt,
            );
            database.updateNfce(authorized, now: now);
            answered += 1;
            if (authorized.isNfe) await onNfeAuthorized?.call(authorized);
            logger?.info('NFC-e transmitida e autorizada', fields: {'number': nfce.number, 'emission_type': nfce.emissionType});
          case SefazCanceled():
            database.updateNfce(nfce.copyWith(status: 'canceled', statusCode: result.statusCode, reason: result.reason), now: now);
            answered += 1;
            logger?.info('NFC-e cancelada na Sefaz', fields: {'number': nfce.number, 'status_code': result.statusCode});
          case SefazRejected():
            database.updateNfce(nfce.copyWith(status: 'rejected', statusCode: result.statusCode, reason: result.reason), now: now);
            answered += 1;
            logger?.warn('NFC-e transmitida e recusada', fields: {'number': nfce.number, 'status_code': result.statusCode});
          case SefazUnavailable() || SefazDuplicate() || SefazNotFound():
            // A Sefaz continua sem responder (ou sem o protocolo ainda): para a rodada e tenta na próxima.
            database.countNfceAttempt(nfce.id, now: now);
            return answered;
        }
      }
      return answered;
    } finally {
      _running = false;
    }
  }
}
