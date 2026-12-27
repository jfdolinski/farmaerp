/// Hora do PDV pelo relógio do servidor. O relógio do aparelho pode estar errado, e o PDV não consegue
/// acertá-lo (o Windows pede administrador e o Android não deixa): aqui ele só mede a diferença e
/// devolve a hora corrigida.
///
/// Toda resposta da API traz a hora do servidor (cabeçalho Date), então a conferência acontece ao abrir,
/// a cada sinal de vida e em cada consulta. Entre uma e outra, a hora anda por um cronômetro que não
/// depende do relógio: mudar a hora do aparelho com o PDV aberto não muda a hora das vendas.
///
/// Sem nenhuma conferência desde que abriu (sem internet), vale a hora do aparelho.
class ServerClock {
  ServerClock({DateTime Function()? device, Duration Function()? elapsed, this.pausesAsleep = false})
    : _device = device ?? DateTime.now,
      _elapsed = elapsed ?? _stopwatch();

  /// A partir daqui a pessoa é avisada.
  static const alertAfter = Duration(minutes: 5);

  /// Diferença pequena entre duas conferências (rede, arredondamento): a hora não fica pulando.
  static const jitter = Duration(seconds: 2);

  /// Resposta que demorou mais que isso não serve para acertar a hora.
  static const slowest = Duration(seconds: 6);

  final DateTime Function() _device;
  final Duration Function() _elapsed;

  /// O cronômetro para quando o aparelho dorme (Android e Linux). Aí, se o relógio andou mais que o
  /// cronômetro, vale o relógio.
  final bool pausesAsleep;

  ({DateTime server, DateTime device, Duration elapsed})? _anchor;
  DateTime? _floor;
  final _listeners = <void Function()>[];

  /// Chamado a cada conferência com o servidor.
  void Function(DateTime server)? onChecked;

  static Duration Function() _stopwatch() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  /// Já conferiu com o servidor desde que abriu.
  bool get checked => _anchor != null;

  /// A hora certa: a do servidor, ou a do aparelho enquanto não houve conferência.
  DateTime now() {
    final anchor = _anchor;
    final device = _device();
    if (anchor == null) return device;
    var passed = _elapsed() - anchor.elapsed;
    if (pausesAsleep) {
      final byDevice = device.difference(anchor.device);
      if (byDevice > passed) passed = byDevice;
    }
    return anchor.server.add(passed).toLocal();
  }

  /// Quanto o relógio do aparelho está adiantado (ou atrasado, negativo).
  Duration get drift => _device().difference(now());

  /// Aberto sem internet com o relógio antes de algo que já aconteceu: está atrasado, com certeza.
  bool get behindHistory {
    final floor = _floor;
    return !checked && floor != null && _device().isBefore(floor.subtract(alertAfter));
  }

  /// Relógio do aparelho longe do servidor.
  bool get wrong => checked && drift.abs() >= alertAfter;

  /// O que já aconteceu neste caixa (última venda, última conferência): o relógio não pode estar antes.
  void remember(Iterable<DateTime?> past) {
    for (final moment in past) {
      if (moment != null && (_floor == null || moment.isAfter(_floor!))) _floor = moment;
    }
  }

  /// Hora que veio na resposta do servidor. [roundTrip] é quanto a resposta demorou.
  void check(DateTime server, {required Duration roundTrip}) {
    if (roundTrip > slowest) return;
    // O cabeçalho vem sem os milésimos (meio segundo, na média), e foi escrito no meio do caminho.
    final arrived = server.toUtc().add(const Duration(milliseconds: 500)).add(roundTrip ~/ 2);
    if (_anchor == null || now().difference(arrived).abs() >= jitter) {
      _anchor = (server: arrived, device: _device(), elapsed: _elapsed());
    }
    onChecked?.call(arrived);
    for (final listener in [..._listeners]) {
      listener();
    }
  }

  void addListener(void Function() listener) => _listeners.add(listener);
  void removeListener(void Function() listener) => _listeners.remove(listener);
}

/// O relógio do PDV: um só para o programa inteiro.
ServerClock pdvClock = ServerClock();

/// A hora do PDV. Usar sempre esta, nunca `DateTime.now()`, em tudo o que é gravado, impresso ou
/// comparado com datas da central.
DateTime pdvNow() => pdvClock.now();
