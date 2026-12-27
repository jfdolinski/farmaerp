import '../core/local_logger.dart';
import '../core/server_clock.dart';
import '../local/local_database.dart';
import 'nfce_emitter.dart';
import 'nfce_retransmitter.dart';

/// Pedidos da retaguarda para reenviar a nota de uma venda deste caixa (descem nos dados fiscais).
/// Em contingência ou pendente: transmite agora. Recusada: monta de novo com o mesmo número. Sem
/// nota: emite. O resultado sobe pela outbox e aparece na auditoria da venda; o pedido não é
/// atendido duas vezes.
class NfceResendProcessor {
  NfceResendProcessor({
    required this.database,
    required this.emitter,
    required this.retransmitter,
    this.logger,
    DateTime Function()? clock,
  }) : _clock = clock ?? pdvNow;

  final LocalDatabase database;
  final NfceEmitter emitter;
  final NfceRetransmitter retransmitter;
  final LocalLogger? logger;
  final DateTime Function() _clock;
  bool _running = false;

  /// Atende os pedidos que esperam este caixa. Devolve quantos atendeu.
  Future<int> tick() async {
    if (_running) return 0;
    final requests = [
      for (final item in ((database.fiscal?['nfce_requests'] as List?) ?? const []).whereType<Map>())
        if (item['id'] is String && item['sale_id'] is String && !database.nfceRequestDone(item['id'] as String))
          (id: item['id'] as String, saleId: item['sale_id'] as String),
    ];
    if (requests.isEmpty) return 0;
    _running = true;
    try {
      for (final request in requests) {
        final result = await _handle(request.saleId);
        final now = _clock();
        database.enqueue('nfce_resend_result', {
          'request_id': request.id,
          'status': result.code == null ? 'done' : 'failed',
          'code': ?result.code,
          'detail': ?result.detail,
        }, now: now);
        database.markNfceRequestDone(request.id, now: now);
        logger?.info('Pedido de reenvio da nota atendido', fields: {'status': result.code == null ? 'done' : 'failed', 'error_code': ?result.code});
      }
      return requests.length;
    } finally {
      _running = false;
    }
  }

  Future<({String? code, String? detail})> _handle(String saleId) async {
    final current = database.nfceOfSale(saleId);
    if (current != null && current.authorized) return (code: null, detail: 'A nota já estava autorizada.');
    // Em contingência ou pendente: a rodada de transmissão leva esta nota junto.
    if (current != null && (current.status == 'contingency' || current.status == 'pending')) {
      await retransmitter.tick();
      final after = database.nfceOfSale(saleId);
      if (after != null && after.authorized) return (code: null, detail: null);
      return (code: 'FA737', detail: after?.reason);
    }
    // NFC-e desligada: só a venda sem nota sai com a simulada (caixa de homologação). A recusada de
    // verdade fica como está (a central não troca a série nem o número de uma nota já registrada).
    if (!emitter.enabled && !(emitter.simulating && current == null)) return (code: 'FA730', detail: null);
    final cart = cartForSale(database, saleId);
    if (cart == null) return (code: 'FA698', detail: null);
    if (!hasFiscalItems(cart)) return (code: 'FA695', detail: null);
    final outcome = await emitter.emit(saleId: saleId, cart: cart, reuse: current?.status == 'rejected' ? current : null);
    final document = outcome?.nfce;
    if (document != null) database.saveNfce(document, now: _clock());
    if (document != null && document.authorized) return (code: null, detail: null);
    if (document?.status == 'contingency') return (code: 'FA739', detail: document?.reason);
    return (code: outcome?.noticeCode ?? 'FA698', detail: document?.reason ?? outcome?.detail);
  }
}
