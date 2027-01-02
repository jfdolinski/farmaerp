import 'dart:math';

import 'package:flutter/material.dart';

import 'counting.dart';
import 'desk.dart';
import 'log.dart';
import 'pose.dart';
import 'pose_station.dart';

const brand = Color(0xFFC8401F);

/// O que o painel de uma função pode pedir à tela.
class StationActions {
  const StationActions({required this.save, required this.leave});

  /// Guarda e redesenha.
  final VoidCallback save;

  /// Volta para a escolha da função.
  final VoidCallback leave;
}

/// Função deste celular na loja. Cada uma guarda os próprios números e marcas na imagem.
abstract class Station {
  String get id;
  String get title;

  /// Conta o movimento da loja. O calibrador não conta: tem o próprio painel ([panel]).
  bool get counts => true;

  /// Usa a câmera da frente.
  bool front = false;

  /// Tempo entre um quadro analisado e outro. Analisar menos gasta menos bateria e esquenta menos.
  Duration get pace;

  Widget panel(BuildContext context, StationActions actions) => const SizedBox();

  /// Leitura a mais do quadro, antes de [observe].
  Future<void> analyze(Frame frame, List<PersonBox> people) async {}

  /// Pontos que se arrastam no ajuste, em partes da imagem (0 a 1).
  List<Point<double>> get handles;
  void moveHandle(int index, Point<double> to);

  /// Um quadro analisado. True: algum número mudou, hora de guardar.
  bool observe(List<PersonBox> people, Frame frame, Duration now, DateTime wall);

  /// O que foi contado desde a última vez, para o Suri web. Esvazia a lista.
  List<CounterEvent> takeEvents() => const [];

  /// Clientes esperando e atendentes no balcão agora.
  ({int waiting, int staff})? get live => null;

  /// Recomeça a seguir as pessoas, sem mexer nos números (ao ajustar as marcas).
  void restart();

  /// Zera os números.
  void clear();

  Map<String, Object> toJson();
  void restore(Map<String, dynamic> json);

  void paint(Canvas canvas, Size size, Frame frame, List<PersonBox> people, {required bool editing});

  /// Os números, no painel.
  Widget numbers(BuildContext context);

  /// Explicação e opções do ajuste. [changed] redesenha a tela.
  List<Widget> settings(BuildContext context, VoidCallback changed);
  String get adjustLabel;

  /// Resumo dos números para a pergunta antes de zerar.
  String get summary;
}

/// As funções que existem, na ordem da tela de escolha.
List<Station> allStations(Future<PoseReader> Function() openPose) => [DeskStation(), DoorStation(), PoseStation(openPose)];

class DoorStation extends Station {
  final _counter = PeopleCounter(DoorLine.standard);
  int entered = 0;
  int left = 0;
  List<CounterEvent> _events = [];

  @override
  List<CounterEvent> takeEvents() {
    final events = _events;
    _events = [];
    return events;
  }

  @override
  String get id => 'door';

  /// Na porta a pessoa passa depressa.
  @override
  Duration get pace => const Duration(milliseconds: 125);
  @override
  String get title => 'Porta';
  @override
  String get adjustLabel => 'Ajustar a linha';
  @override
  String get summary => '$entered entraram, $left saíram';

  @override
  List<Point<double>> get handles => [_counter.line.a, _counter.line.b];

  @override
  void moveHandle(int index, Point<double> to) {
    final line = _counter.line;
    // Pontas juntas não formam uma linha.
    if (to.distanceTo(index == 0 ? line.b : line.a) < 0.15) return;
    _counter.changeLine(index == 0 ? DoorLine(to, line.b, insideLeft: line.insideLeft) : DoorLine(line.a, to, insideLeft: line.insideLeft));
  }

  @override
  bool observe(List<PersonBox> people, Frame frame, Duration now, DateTime wall) {
    final crossings = _counter.update(people, frame, now);
    for (final crossing in crossings) {
      crossing == Crossing.entered ? entered += 1 : left += 1;
      _events.add(CounterEvent(crossing == Crossing.entered ? 'entered' : 'left', wall));
    }
    return crossings.isNotEmpty;
  }

  @override
  void restart() => _counter.reset();

  @override
  void clear() {
    entered = 0;
    left = 0;
    restart();
  }

  @override
  Map<String, Object> toJson() => {..._counter.line.toJson(), 'entered': entered, 'left': left};

  @override
  void restore(Map<String, dynamic> json) {
    _counter.changeLine(DoorLine.fromJson(json));
    entered = json['entered'] as int;
    left = json['left'] as int;
  }

  @override
  void paint(Canvas canvas, Size size, Frame frame, List<PersonBox> people, {required bool editing}) {
    for (final person in people) {
      paintPerson(canvas, size, frame, person);
    }
    final line = _counter.line;
    final a = Offset(line.a.x * size.width, line.a.y * size.height);
    final b = Offset(line.b.x * size.width, line.b.y * size.height);
    canvas.drawLine(
      a,
      b,
      Paint()
        ..color = Colors.black
        ..strokeWidth = 7,
    );
    canvas.drawLine(
      a,
      b,
      Paint()
        ..color = brand
        ..strokeWidth = 4,
    );
    // Para o lado de dentro: à direita de quem vai de a para b, ou à esquerda.
    final along = (b - a) / max((b - a).distance, 1);
    final inside = line.insideLeft ? Offset(along.dy, -along.dx) : Offset(-along.dy, along.dx);
    final middle = (a + b) / 2;
    paintLabel(canvas, size, 'DENTRO', middle + inside * 30);
    paintLabel(canvas, size, 'FORA', middle - inside * 30);
  }

  @override
  Widget numbers(BuildContext context) => Row(
    children: [
      Expanded(child: BigNumber('Entraram', entered, key: const ValueKey('entered'))),
      Expanded(child: BigNumber('Saíram', left, key: const ValueKey('left'))),
    ],
  );

  @override
  List<Widget> settings(BuildContext context, VoidCallback changed) => [
    const Text(
      'Arraste as duas pontas até a linha atravessar a passagem da porta, na altura do meio do corpo das pessoas. '
      'O lado escrito DENTRO é o da loja.',
    ),
    const SizedBox(height: 12),
    OutlinedButton(
      onPressed: () {
        _counter.changeLine(_counter.line.flipped());
        changed();
      },
      child: const Text('Trocar o lado de dentro'),
    ),
  ];
}

class DeskStation extends Station {
  final monitor = DeskMonitor();

  @override
  List<CounterEvent> takeEvents() {
    final events = [...monitor.events];
    monitor.events.clear();
    return events;
  }

  @override
  ({int waiting, int staff})? get live => (waiting: monitor.waiting, staff: monitor.staffNow);

  @override
  String get id => 'desk';

  /// No balcão as pessoas ficam paradas.
  @override
  Duration get pace => const Duration(milliseconds: 330);
  @override
  String get title => 'Balcão';
  @override
  String get adjustLabel => 'Ajustar as áreas e os tempos';
  @override
  String get summary {
    final totals = monitor.totals;
    return '${totals.arrived} chegaram, ${totals.attended} atendidos, ${totals.walkedOut} foram embora sem atendimento';
  }

  @override
  List<Point<double>> get handles => [...monitor.customers.corners, ...monitor.staff.corners];

  @override
  void moveHandle(int index, Point<double> to) {
    index < 4 ? monitor.customers = monitor.customers.moved(index, to) : monitor.staff = monitor.staff.moved(index - 4, to);
  }

  @override
  bool observe(List<PersonBox> people, Frame frame, Duration now, DateTime wall) => monitor.update(people, frame, now, wall);

  @override
  void restart() => monitor.reset();

  @override
  void clear() {
    monitor
      ..reset()
      ..totals = DeskTotals();
  }

  @override
  Map<String, Object> toJson() => {
    'customers': monitor.customers.toJson(),
    'staff': monitor.staff.toJson(),
    'rules': monitor.rules.toJson(),
    'totals': monitor.totals.toJson(),
  };

  @override
  void restore(Map<String, dynamic> json) {
    monitor
      ..reset()
      ..customers = Zone.fromJson(json['customers'] as List)
      ..staff = Zone.fromJson(json['staff'] as List)
      ..rules = DeskRules.fromJson(json['rules'] as Map<String, dynamic>)
      ..totals = DeskTotals.fromJson(json['totals'] as Map<String, dynamic>);
  }

  @override
  void paint(Canvas canvas, Size size, Frame frame, List<PersonBox> people, {required bool editing}) {
    _zone(canvas, size, monitor.customers, brand, 'CLIENTES');
    _zone(canvas, size, monitor.staff, const Color(0xFF2F6FDE), 'ATENDENTES');
    for (final person in people) {
      paintPerson(canvas, size, frame, person);
    }
    if (editing) return;
    final scale = size.width / frame.width;
    for (final label in monitor.labels) {
      paintLabel(canvas, size, label.text, Offset(label.box.center.x * scale, label.box.top * scale + 12));
    }
  }

  void _zone(Canvas canvas, Size size, Zone zone, Color color, String name) {
    final points = [for (final point in zone.corners) Offset(point.x * size.width, point.y * size.height)];
    final path = Path()..addPolygon(points, true);
    canvas
      ..drawPath(path, Paint()..color = color.withValues(alpha: 0.16))
      ..drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..color = color,
      );
    final bottom = points.reduce((a, b) => a.dy > b.dy ? a : b).dy;
    final middle = points.fold(0.0, (sum, point) => sum + point.dx) / points.length;
    paintLabel(canvas, size, name, Offset(middle, bottom - 14));
  }

  @override
  Widget numbers(BuildContext context) {
    final totals = monitor.totals;
    String two(int value) => value.toString().padLeft(2, '0');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BigNumber('Foram embora sem atendimento', totals.walkedOut, key: const ValueKey('walkedOut')),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(child: BigNumber('Chegaram', totals.arrived, key: const ValueKey('arrived'), small: true)),
            Expanded(child: BigNumber('Atendidos', totals.attended, key: const ValueKey('attended'), small: true)),
            Expanded(child: BigNumber('Não sei', totals.unknown, key: const ValueKey('unknown'), small: true)),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          'Agora: ${monitor.waiting} esperando, ${monitor.staffNow} no atendimento\n'
          'Espera média ${clock(totals.average)}, maior ${clock(totals.longest)}',
          textAlign: TextAlign.center,
        ),
        for (final item in totals.walkOuts.take(5))
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '${two(item.at.hour)}:${two(item.at.minute)} esperou ${clock(item.waited)}, ${item.staff.label}',
              textAlign: TextAlign.center,
            ),
          ),
      ],
    );
  }

  @override
  List<Widget> settings(BuildContext context, VoidCallback changed) {
    final rules = monitor.rules;
    return [
      const Text(
        'Arraste os cantos. CLIENTES: onde o cliente para na frente do balcão. ATENDENTES: o lado de dentro. '
        'Vale o meio do corpo da pessoa, e as áreas não devem se cruzar.',
      ),
      const SizedBox(height: 12),
      _Seconds(
        label: 'Parado por quanto tempo é cliente esperando',
        value: rules.arriveSeconds,
        min: 5,
        max: 60,
        onChanged: (value) {
          monitor.rules = DeskRules(arriveSeconds: value, attendSeconds: rules.attendSeconds);
          changed();
        },
      ),
      _Seconds(
        label: 'Atendente na frente por quanto tempo é atendimento',
        value: rules.attendSeconds,
        min: 2,
        max: 30,
        onChanged: (value) {
          monitor.rules = DeskRules(arriveSeconds: rules.arriveSeconds, attendSeconds: value);
          changed();
        },
      ),
    ];
  }
}

/// Tempo em segundos, com menos e mais.
class _Seconds extends StatelessWidget {
  const _Seconds({required this.label, required this.value, required this.min, required this.max, required this.onChanged});

  final String label;
  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(child: Text(label)),
      IconButton(tooltip: 'Diminuir', onPressed: value > min ? () => onChanged(value - 1) : null, icon: const Icon(Icons.remove)),
      Text('$value s'),
      IconButton(tooltip: 'Aumentar', onPressed: value < max ? () => onChanged(value + 1) : null, icon: const Icon(Icons.add)),
    ],
  );
}

class BigNumber extends StatelessWidget {
  const BigNumber(this.label, this.value, {super.key, this.small = false});

  final String label;
  final int value;
  final bool small;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context).textTheme;
    return Column(
      children: [
        Text('$value', style: (small ? theme.headlineMedium : theme.displayMedium)?.copyWith(fontWeight: FontWeight.w600)),
        Text(label, textAlign: TextAlign.center),
      ],
    );
  }
}

void paintPerson(Canvas canvas, Size size, Frame frame, PersonBox person) {
  final scale = size.width / frame.width;
  final box = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2
    ..color = Colors.white;
  canvas
    ..drawRect(Rect.fromLTRB(person.left * scale, person.top * scale, person.right * scale, person.bottom * scale), box)
    ..drawCircle(Offset(person.center.x * scale, person.center.y * scale), 4, Paint()..color = Colors.white);
}

void paintLabel(Canvas canvas, Size size, String text, Offset center, {double fontSize = 15}) {
  final painter = TextPainter(
    text: TextSpan(
      text: ' $text ',
      style: TextStyle(color: Colors.white, backgroundColor: Colors.black87, fontSize: fontSize, fontWeight: FontWeight.w600),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  final at = center - Offset(painter.width / 2, painter.height / 2);
  painter.paint(
    canvas,
    Offset(at.dx.clamp(0, max(0, size.width - painter.width)).toDouble(), at.dy.clamp(0, max(0, size.height - painter.height)).toDouble()),
  );
  painter.dispose();
}
