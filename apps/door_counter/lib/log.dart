import 'dart:math';

/// O que este celular tem para mandar ao Suri web: só números, sem nada da câmera. Fica guardado até a
/// central confirmar, então ficar sem internet não perde a contagem.

/// Um atendimento do balcão ou uma passagem na porta.
class CounterEvent {
  CounterEvent(this.kind, this.at, {this.waited, this.staff, String? id}) : id = id ?? uuidV7(at);

  /// Criado aqui: se o mesmo registro for mandado de novo, a central não conta duas vezes.
  final String id;

  /// 'attended', 'walked_out' e 'unknown' no balcão; 'entered' e 'left' na porta.
  final String kind;

  /// Quando o cliente chegou ao balcão, ou passou pela porta.
  final DateTime at;
  final Duration? waited;

  /// O que havia do outro lado para quem foi embora: 'none', 'busy' ou 'free'.
  final String? staff;

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind,
    'at': at.toUtc().toIso8601String(),
    if (waited case final waited?) 'waited': waited.inSeconds.clamp(0, 86400),
    'staff': ?staff,
  };

  static CounterEvent fromJson(Map<String, dynamic> json) => CounterEvent(
    json['kind'] as String,
    DateTime.parse(json['at'] as String),
    id: json['id'] as String,
    waited: json['waited'] is int ? Duration(seconds: json['waited'] as int) : null,
    staff: json['staff'] as String?,
  );
}

/// Bateria e temperatura do celular. Null: o aparelho não informou.
class Health {
  const Health({this.battery, this.charging, this.temperature});

  /// Carga, de 0 a 100.
  final int? battery;

  /// Ligado na tomada.
  final bool? charging;

  /// Graus Celsius da bateria.
  final double? temperature;
}

/// Tempo contado em 10 minutos, com a menor carga e a maior temperatura.
class _Slot {
  _Slot(this.station, this.at);

  final String station;
  final DateTime at;
  int milliseconds = 0;
  int? battery;
  double? temperature;

  Map<String, Object?> toJson() => {
    'station': station,
    'at': at.toIso8601String(),
    'seconds': (milliseconds ~/ 1000).clamp(0, 600),
    'battery': ?battery,
    'temperature': ?temperature,
  };

  static _Slot fromJson(Map<String, dynamic> json) => _Slot(json['station'] as String, DateTime.parse(json['at'] as String))
    ..milliseconds = (json['seconds'] as int) * 1000
    ..battery = json['battery'] as int?
    ..temperature = (json['temperature'] as num?)?.toDouble();
}

/// Ligação com a filial e o que falta mandar.
class CounterLog {
  /// Chave deste celular na central. Null: não está ligado, e nada é juntado.
  String? token;
  String name = '';
  String branch = '';
  DateTime? sentAt;

  final _events = <CounterEvent>[];
  final _slots = <_Slot>[];

  /// Meses de movimento sem internet. Passando disso, os mais antigos saem.
  static const _maxEvents = 10000;
  static const _maxSlots = 5000;

  /// O que cabe num envio.
  static const _batch = 200;

  bool get linked => token != null;
  int get waiting => _events.length;

  void link(String newToken, {required String name, required String branch}) {
    unlink();
    token = newToken;
    this.name = name;
    this.branch = branch;
  }

  /// Os números que não foram mandados eram da ligação antiga.
  void unlink() {
    token = null;
    sentAt = null;
    _events.clear();
    _slots.clear();
  }

  void add(Iterable<CounterEvent> events) {
    if (!linked) return;
    _events.addAll(events);
    if (_events.length > _maxEvents) _events.removeRange(0, _events.length - _maxEvents);
  }

  _Slot _slot(String station, DateTime wall) {
    final at = _start(wall);
    for (final slot in _slots.reversed) {
      if (slot.station == station && slot.at == at) return slot;
    }
    final slot = _Slot(station, at);
    _slots.add(slot);
    if (_slots.length > _maxSlots) _slots.removeAt(0);
    return slot;
  }

  /// Começo do período de 10 minutos.
  static DateTime _start(DateTime wall) {
    const size = 10 * 60 * 1000;
    return DateTime.fromMillisecondsSinceEpoch(wall.millisecondsSinceEpoch ~/ size * size, isUtc: true);
  }

  /// Mais [time] contando nesta função.
  void counted(String station, DateTime wall, Duration time) {
    if (linked) _slot(station, wall).milliseconds += time.inMilliseconds;
  }

  void health(String station, DateTime wall, Health health) {
    if (!linked) return;
    final slot = _slot(station, wall);
    if (health.battery case final value?) slot.battery = min(slot.battery ?? value, value);
    if (health.temperature case final value?) slot.temperature = max(slot.temperature ?? value, value);
  }

  /// O próximo envio.
  ({List<CounterEvent> events, List<Map<String, Object?>> slots}) batch() =>
      (events: _events.take(_batch).toList(), slots: [for (final slot in _slots.take(_batch)) slot.toJson()]);

  /// A central confirmou. O período de agora continua aqui: o tempo dele ainda está correndo.
  void sent(({List<CounterEvent> events, List<Map<String, Object?>> slots}) batch, DateTime wall) {
    final ids = {for (final event in batch.events) event.id};
    _events.removeWhere((event) => ids.contains(event.id));
    final done = {for (final slot in batch.slots) (slot['station'], slot['at'])};
    final now = _start(wall);
    _slots.removeWhere((slot) => slot.at.isBefore(now) && done.contains((slot.station, slot.at.toIso8601String())));
    sentAt = wall;
  }

  Map<String, Object?> toJson() => {
    'token': token,
    'name': name,
    'branch': branch,
    'sent_at': sentAt?.toIso8601String(),
    'events': [for (final event in _events) event.toJson()],
    'slots': [for (final slot in _slots) slot.toJson()],
  };

  void restore(Map<String, dynamic> json) {
    unlink();
    final events = [for (final item in json['events'] as List) CounterEvent.fromJson(item as Map<String, dynamic>)];
    final slots = [for (final item in json['slots'] as List) _Slot.fromJson(item as Map<String, dynamic>)];
    name = json['name'] as String;
    branch = json['branch'] as String;
    sentAt = json['sent_at'] == null ? null : DateTime.parse(json['sent_at'] as String);
    token = json['token'] as String?;
    _events.addAll(events);
    _slots.addAll(slots);
  }
}

final _random = Random.secure();

/// UUID versão 7, com a hora na frente.
String uuidV7(DateTime at) {
  final bytes = [
    for (var shift = 40; shift >= 0; shift -= 8) (at.millisecondsSinceEpoch ~/ (1 << shift)) & 0xff,
    for (var i = 0; i < 10; i++) _random.nextInt(256),
  ];
  bytes[6] = bytes[6] & 0x0f | 0x70;
  bytes[8] = bytes[8] & 0x3f | 0x80;
  final hex = [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}
