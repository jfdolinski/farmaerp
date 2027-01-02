import 'dart:math';

import 'counting.dart';
import 'log.dart';

/// Contas do balcão, sem câmera e sem tela: quem chegou, quem foi atendido, quem foi embora sem
/// atendimento e quanto esperou. Atendente e cliente se separam só pelo lado do balcão, sem rosto.

/// Área marcada na imagem: quatro cantos, em partes da imagem (0 a 1).
class Zone {
  const Zone(this.corners);

  final List<Point<double>> corners;

  Zone moved(int corner, Point<double> to) => Zone([
    for (final (i, point) in corners.indexed)
      if (i == corner) to else point,
  ]);

  bool contains(Point<double> point, Frame frame) {
    final x = point.x / frame.width, y = point.y / frame.height;
    var inside = false;
    for (var i = 0, j = corners.length - 1; i < corners.length; j = i++) {
      final a = corners[i], b = corners[j];
      if ((a.y > y) != (b.y > y) && x < (b.x - a.x) * (y - a.y) / (b.y - a.y) + a.x) inside = !inside;
    }
    return inside;
  }

  List<double> toJson() => [
    for (final point in corners) ...[point.x, point.y],
  ];

  static Zone fromJson(List<dynamic> json) {
    final v = [for (final value in json) (value as num).toDouble()];
    return Zone([for (var i = 0; i < 8; i += 2) Point(v[i], v[i + 1])]);
  }
}

/// Tempos que valem para o balcão, ajustáveis na tela.
class DeskRules {
  const DeskRules({this.arriveSeconds = 10, this.attendSeconds = 5});

  /// Parado na área do cliente por este tempo, chegou para ser atendido. Antes disso, só passou.
  final int arriveSeconds;

  /// Atendente na frente do cliente por este tempo: foi atendido.
  final int attendSeconds;

  Map<String, Object> toJson() => {'arrive': arriveSeconds, 'attend': attendSeconds};

  static DeskRules fromJson(Map<String, dynamic> json) =>
      DeskRules(arriveSeconds: json['arrive'] as int, attendSeconds: json['attend'] as int);
}

/// O que havia do outro lado enquanto o cliente esperava.
enum StaffThen {
  none('sem atendente no balcão'),
  busy('atendentes ocupados'),
  free('havia atendente livre');

  const StaffThen(this.label);

  final String label;
}

/// Cliente que foi embora sem atendimento.
class WalkOut {
  const WalkOut(this.at, this.waited, this.staff);

  final DateTime at;
  final Duration waited;
  final StaffThen staff;

  Map<String, Object> toJson() => {'at': at.toIso8601String(), 'waited': waited.inSeconds, 'staff': staff.name};

  static WalkOut fromJson(Map<String, dynamic> json) => WalkOut(
    DateTime.parse(json['at'] as String),
    Duration(seconds: json['waited'] as int),
    StaffThen.values.byName(json['staff'] as String),
  );
}

/// Números da contagem do balcão.
class DeskTotals {
  int arrived = 0;
  int attended = 0;

  /// Sumiu da imagem no meio da área: não dá para dizer se foi embora.
  int unknown = 0;
  int walkedOut = 0;
  Duration waited = Duration.zero;
  Duration longest = Duration.zero;

  /// Os últimos que foram embora, do mais novo para o mais antigo.
  final walkOuts = <WalkOut>[];

  /// Espera média de quem foi atendido ou foi embora.
  Duration get average => attended + walkedOut == 0 ? Duration.zero : waited ~/ (attended + walkedOut);

  void _addWait(Duration value) {
    waited += value;
    if (value > longest) longest = value;
  }

  Map<String, Object> toJson() => {
    'arrived': arrived,
    'attended': attended,
    'unknown': unknown,
    'walked_out': walkedOut,
    'waited_ms': waited.inMilliseconds,
    'longest_ms': longest.inMilliseconds,
    'walk_outs': [for (final item in walkOuts) item.toJson()],
  };

  static DeskTotals fromJson(Map<String, dynamic> json) => DeskTotals()
    ..arrived = json['arrived'] as int
    ..attended = json['attended'] as int
    ..unknown = json['unknown'] as int
    ..walkedOut = json['walked_out'] as int
    ..waited = Duration(milliseconds: json['waited_ms'] as int)
    ..longest = Duration(milliseconds: json['longest_ms'] as int)
    ..walkOuts.addAll([for (final item in json['walk_outs'] as List) WalkOut.fromJson(item as Map<String, dynamic>)]);
}

/// Um cliente no balcão, da chegada até ir embora.
class _Visit {
  _Visit(this.since, this.wall, this.box);

  final Duration since;

  /// Hora da chegada.
  final DateTime wall;
  PersonBox box;

  /// Última vez dentro da área.
  late Duration insideAt = since;
  bool arrived = false;
  Duration? attendedAt;

  /// Tempo com um atendente na frente, e desde quando.
  Duration served = Duration.zero;
  Duration? servedSince;
  Duration staffTime = Duration.zero;
  Duration freeTime = Duration.zero;

  /// Sumiu da imagem neste momento: pode voltar a aparecer no mesmo lugar.
  Duration? lostAt;

  StaffThen get staff {
    const enough = Duration(seconds: 3);
    if (freeTime >= enough) return StaffThen.free;
    return staffTime >= enough ? StaffThen.busy : StaffThen.none;
  }
}

/// O que a tela escreve em cada pessoa.
typedef DeskLabel = ({PersonBox box, String text});

class DeskMonitor {
  DeskMonitor({this.customers = standardCustomers, this.staff = standardStaff, this.rules = const DeskRules(), DeskTotals? totals})
    : totals = totals ?? DeskTotals();

  /// Celular atrás do balcão, no alto: atendentes embaixo na imagem, clientes em cima.
  static const standardCustomers = Zone([Point(0.05, 0.1), Point(0.95, 0.1), Point(0.95, 0.48), Point(0.05, 0.48)]);
  static const standardStaff = Zone([Point(0.05, 0.54), Point(0.95, 0.54), Point(0.95, 0.95), Point(0.05, 0.95)]);

  Zone customers;
  Zone staff;
  DeskRules rules;
  DeskTotals totals;

  /// Um registro por atendimento terminado, para o Suri web. Quem usa esvazia.
  final events = <CounterEvent>[];

  /// No balcão as pessoas ficam paradas e uma tapa a outra: espera mais antes de dar alguém por perdido.
  final _tracker = PeopleTracker(patience: const Duration(seconds: 3));
  final _visits = <Track, _Visit>{};
  final _lost = <_Visit>[];
  Duration? _last;

  /// Agora: clientes esperando e atendentes no balcão.
  int waiting = 0;
  int staffNow = 0;
  List<DeskLabel> labels = const [];

  /// Fora da área por este tempo: foi embora. Menos do que isso é um passo para o lado.
  static const _outside = Duration(seconds: 3);

  /// Quem sumiu pode reaparecer no mesmo lugar (alguém passou na frente).
  static const _comeBack = Duration(seconds: 15);
  static const _keep = 100;

  /// Recomeça a seguir as pessoas. De quem ainda esperava, não dá mais para saber o fim.
  void reset() {
    [..._visits.values, ..._lost].forEach(_unknown);
    _tracker.reset();
    _visits.clear();
    _lost.clear();
    _last = null;
    waiting = 0;
    staffNow = 0;
    labels = const [];
  }

  /// Devolve true quando algum número mudou.
  bool update(List<PersonBox> people, Frame frame, Duration now, DateTime wall) {
    final before = (totals.arrived, totals.attended, totals.walkedOut, totals.unknown);
    final step = now - (_last ?? now);
    _last = now;
    for (final track in _tracker.update(people, now)) {
      final visit = _visits.remove(track);
      if (visit != null) _gone(visit, track.box, frame, now, wall);
    }
    // Uma vez só na imagem pode ser reflexo.
    final seen = [
      for (final track in _tracker.tracks)
        if (track.hits >= PeopleCounter.minHits) track,
    ];
    final attendants = [
      for (final track in seen)
        if (staff.contains(track.box.center, frame)) track,
    ];

    for (final track in seen) {
      if (track.seenAt != now) continue;
      final inside = customers.contains(track.box.center, frame);
      var visit = _visits[track];
      if (visit == null) {
        if (!inside) continue;
        visit = _visits[track] = _back(track.box) ?? _Visit(now, wall, track.box);
      }
      visit.box = track.box;
      if (inside) {
        visit.insideAt = now;
      } else if (now - visit.insideAt >= _outside) {
        _visits.remove(track);
        _finish(visit, now, wall);
      }
    }

    // Cada atendente atende o cliente mais perto, se estiver mesmo na frente dele.
    final served = <_Visit>{};
    var free = 0;
    for (final attendant in attendants) {
      _Visit? nearest;
      var distance = double.infinity;
      for (final visit in _visits.values) {
        final away = visit.box.center.distanceTo(attendant.box.center) / max(visit.box.height, attendant.box.height);
        if (away < distance) (nearest, distance) = (visit, away);
      }
      if (nearest != null && distance < 1.3) {
        served.add(nearest);
      } else {
        free += 1;
      }
    }

    for (final visit in _visits.values) {
      if (visit.attendedAt == null) {
        if (attendants.isNotEmpty) visit.staffTime += step;
        if (free > 0) visit.freeTime += step;
      }
      if (served.contains(visit)) {
        visit.servedSince ??= now;
        visit.served += step;
        if (visit.attendedAt == null && visit.served >= Duration(seconds: rules.attendSeconds)) {
          visit.attendedAt = visit.servedSince;
          _arrive(visit);
          totals.attended += 1;
          final waited = visit.servedSince! - visit.since;
          totals._addWait(waited);
          events.add(CounterEvent('attended', visit.wall, waited: waited));
        }
      } else if (visit.attendedAt == null) {
        // O atendente só passou: recomeça.
        visit.served = Duration.zero;
        visit.servedSince = null;
      }
      if (now - visit.since >= Duration(seconds: rules.arriveSeconds)) _arrive(visit);
    }

    _lost.removeWhere((visit) {
      if (now - visit.lostAt! < _comeBack) return false;
      _unknown(visit);
      return true;
    });

    staffNow = attendants.length;
    waiting = _visits.values.where((visit) => visit.arrived && visit.attendedAt == null).length;
    labels = [
      for (final MapEntry(key: track, value: visit) in _visits.entries)
        (box: track.box, text: visit.attendedAt != null ? 'Atendido' : 'Cliente ${clock(now - visit.since)}'),
      for (final track in attendants)
        if (!_visits.containsKey(track)) (box: track.box, text: 'Atendente'),
    ];
    return before != (totals.arrived, totals.attended, totals.walkedOut, totals.unknown);
  }

  void _arrive(_Visit visit) {
    if (visit.arrived) return;
    visit.arrived = true;
    totals.arrived += 1;
  }

  void _unknown(_Visit visit) {
    if (!visit.arrived || visit.attendedAt != null) return;
    totals.unknown += 1;
    events.add(CounterEvent('unknown', visit.wall));
  }

  /// Saiu da área andando.
  void _finish(_Visit visit, Duration now, DateTime wall) {
    if (!visit.arrived || visit.attendedAt != null) return;
    final waited = visit.insideAt - visit.since;
    totals
      ..walkedOut += 1
      .._addWait(waited)
      ..walkOuts.insert(0, WalkOut(wall.subtract(now - visit.insideAt), waited, visit.staff));
    events.add(CounterEvent('walked_out', visit.wall, waited: waited, staff: visit.staff.name));
    if (totals.walkOuts.length > _keep) totals.walkOuts.removeLast();
  }

  /// Sumiu da imagem: pela beirada ou já fora da área, foi embora; no meio da área, espera reaparecer.
  void _gone(_Visit visit, PersonBox box, Frame frame, Duration now, DateTime wall) {
    final edge = box.left < frame.width * 0.02 || box.right > frame.width * 0.98;
    if (edge || !customers.contains(box.center, frame)) {
      _finish(visit, now, wall);
    } else {
      _lost.add(visit..lostAt = now);
    }
  }

  /// A visita de quem tinha sumido neste mesmo lugar.
  _Visit? _back(PersonBox box) {
    for (final visit in _lost) {
      if (visit.box.center.distanceTo(box.center) < box.height * 0.5) {
        _lost.remove(visit);
        return visit..lostAt = null;
      }
    }
    return null;
  }
}

/// Minutos e segundos: 1:05.
String clock(Duration value) => '${value.inMinutes}:${(value.inSeconds % 60).toString().padLeft(2, '0')}';
