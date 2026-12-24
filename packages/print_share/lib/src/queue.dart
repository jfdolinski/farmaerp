import 'dart:async';

/// Onde está o trabalho mandado para a fila de impressão do Windows.
enum QueueState {
  /// Ainda na fila (ou imprimindo).
  waiting,

  /// Saiu da fila: o Windows entregou o trabalho à impressora. Não é garantia de papel na mão: alguns
  /// drivers tiram da fila mesmo sem imprimir.
  left,

  /// Alguém apagou o trabalho da fila: não saiu.
  removed,

  /// Não deu para saber agora (o Windows ou o servidor de impressão não respondeu).
  unknown;

  static QueueState parse(Object? value) =>
      QueueState.values.firstWhere((state) => state.name == value, orElse: () => QueueState.unknown);
}

/// Motivo que o Windows informa para o trabalho parado. Nem todo driver informa.
enum QueueReason {
  paper('sem papel'),
  door('tampa aberta'),
  jam('papel enroscado'),
  offline('impressora desligada ou sem conexão'),
  paused('impressão em pausa no Windows'),
  attention('a impressora pede atenção');

  const QueueReason(this.label);

  final String label;

  static QueueReason? parse(Object? value) => QueueReason.values.where((reason) => reason.name == value).firstOrNull;
}

/// Uma leitura da fila.
class QueueReading {
  const QueueReading(this.state, [this.reason]);

  final QueueState state;
  final QueueReason? reason;

  @override
  bool operator ==(Object other) => other is QueueReading && other.state == state && other.reason == reason;

  @override
  int get hashCode => Object.hash(state, reason);

  @override
  String toString() => 'QueueReading(${state.name}, ${reason?.name})';
}

/// Um trabalho na fila, neste computador ou no Suri Impressão. Nenhum dos dois métodos falha:
/// o que não deu para saber vira [QueueState.unknown] ou `false`.
abstract interface class QueueJob {
  Future<QueueReading> read();

  /// Tira o trabalho da fila. `true` só quando o Windows aceitou tirar.
  Future<bool> cancel();
}

// Situações do trabalho e da impressora (winspool.h do Windows SDK); o pacote win32 não as traz.
const _jobPaused = 0x1, _jobError = 0x2, _jobDeleting = 0x4, _jobOffline = 0x20, _jobPaperOut = 0x40;
const _jobPrinted = 0x80, _jobDeleted = 0x100, _jobBlocked = 0x200, _jobUser = 0x400, _jobComplete = 0x1000;
const _printerPaused = 0x1, _printerError = 0x2, _printerJam = 0x8, _printerPaperOut = 0x10, _printerOffline = 0x80;
const _printerNotAvailable = 0x1000, _printerUser = 0x100000, _printerDoor = 0x400000;
const _attributeWorkOffline = 0x400;

/// Traduz as situações do Windows. [job]: situação do trabalho (null: não está mais na fila).
QueueReading windowsReading({required int? job, int printer = 0, int attributes = 0}) {
  if (job == null) return const QueueReading(QueueState.left);
  // Impresso ou entregue à impressora, mesmo que continue na lista ("manter documentos impressos").
  if (job & (_jobPrinted | _jobComplete) != 0) return const QueueReading(QueueState.left);
  if (job & (_jobDeleting | _jobDeleted) != 0) return const QueueReading(QueueState.removed);
  return QueueReading(QueueState.waiting, _reason(job, printer, attributes));
}

/// O motivo mais específico primeiro.
QueueReason? _reason(int job, int printer, int attributes) {
  if (job & _jobPaperOut != 0 || printer & _printerPaperOut != 0) return QueueReason.paper;
  if (printer & _printerDoor != 0) return QueueReason.door;
  if (printer & _printerJam != 0) return QueueReason.jam;
  if (job & _jobOffline != 0 || printer & (_printerOffline | _printerNotAvailable) != 0) return QueueReason.offline;
  if (attributes & _attributeWorkOffline != 0) return QueueReason.offline;
  if (job & _jobPaused != 0 || printer & _printerPaused != 0) return QueueReason.paused;
  if (job & (_jobError | _jobBlocked | _jobUser) != 0 || printer & (_printerError | _printerUser) != 0) return QueueReason.attention;
  return null;
}

/// Como terminou (ou está) o acompanhamento.
enum QueueOutcome { left, removed, stuck, unconfirmed }

/// Acompanha um trabalho na fila, sem segurar quem imprimiu: confere a cada [step]; se passar de
/// [limit] ainda na fila, avisa [QueueOutcome.stuck] e segue conferindo mais devagar, para o aviso
/// sair sozinho quando a impressora voltar. Várias consultas seguidas sem resposta no limite: termina sem
/// confirmação (uma só não basta, para não esconder um trabalho parado).
class QueueWatch {
  QueueWatch(
    this.job, {
    required this.onChange,
    this.step = const Duration(milliseconds: 500),
    this.limit = const Duration(seconds: 10),
    this.slowStep = const Duration(seconds: 3),
  }) {
    _schedule(step);
  }

  final QueueJob job;
  final void Function(QueueOutcome outcome, QueueReason? reason) onChange;
  final Duration step;
  final Duration limit;
  final Duration slowStep;

  static const _readTimeout = Duration(seconds: 5);
  static const _silentReads = 5;

  Timer? _timer;
  var _waited = Duration.zero;
  var _closed = false;
  var _stuck = false;
  var _unknowns = 0;
  QueueReason? _reason;

  /// Para de acompanhar, sem avisar mais nada.
  void close() {
    _closed = true;
    _timer?.cancel();
  }

  void _schedule(Duration wait) {
    _timer = Timer(wait, () async {
      _waited += wait;
      QueueReading reading;
      try {
        reading = await job.read().timeout(_readTimeout);
      } on TimeoutException {
        _waited += _readTimeout;
        reading = const QueueReading(QueueState.unknown);
      } catch (_) {
        reading = const QueueReading(QueueState.unknown);
      }
      if (_closed) return;
      _unknowns = reading.state == QueueState.unknown ? _unknowns + 1 : 0;
      switch (reading.state) {
        case QueueState.left:
          return _finish(QueueOutcome.left);
        case QueueState.removed:
          return _finish(QueueOutcome.removed);
        case QueueState.waiting when _stuck ? reading.reason != _reason : _waited >= limit:
          _stuck = true;
          _reason = reading.reason;
          onChange(QueueOutcome.stuck, _reason);
        case QueueState.unknown when !_stuck && _waited >= limit && _unknowns >= _silentReads:
          return _finish(QueueOutcome.unconfirmed);
        case QueueState.waiting || QueueState.unknown:
          break;
      }
      if (!_closed) _schedule(_stuck ? slowStep : step);
    });
  }

  void _finish(QueueOutcome outcome) {
    close();
    onChange(outcome, null);
  }
}
