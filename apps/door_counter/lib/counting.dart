import 'dart:math';
import 'dart:typed_data';

/// Contas da contagem, sem câmera e sem tela: achar as pessoas na resposta do modelo, seguir cada uma
/// de um quadro para o outro e contar quem cruza a linha.

/// Lado da entrada do modelo, em pontos.
const modelSize = 416;

/// Quadro da câmera já em pé e reduzido para caber em [modelSize], com 4 bytes por ponto (RGBA).
class Frame {
  const Frame(this.width, this.height, this.rgba);

  final int width;
  final int height;
  final Uint8List rgba;
}

/// Pessoa achada no quadro. Medidas em pontos do quadro.
class PersonBox {
  const PersonBox(this.left, this.top, this.right, this.bottom, this.score);

  final double left;
  final double top;
  final double right;
  final double bottom;
  final double score;

  double get width => right - left;
  double get height => bottom - top;
  Point<double> get center => Point((left + right) / 2, (top + bottom) / 2);

  PersonBox moved(Point<double> by) => PersonBox(left + by.x, top + by.y, right + by.x, bottom + by.y, score);

  /// Parte comum entre as duas caixas, de 0 a 1.
  double overlap(PersonBox other) {
    final w = min(right, other.right) - max(left, other.left);
    final h = min(bottom, other.bottom) - max(top, other.top);
    if (w <= 0 || h <= 0) return 0;
    final common = w * h;
    return common / (width * height + other.width * other.height - common);
  }
}

/// Entrada do YOLOX: cores na ordem azul, verde e vermelho, de 0 a 255, com a sobra em cinza (114).
Float32List modelInput(Frame frame) {
  const plane = modelSize * modelSize;
  final input = Float32List(plane * 3)..fillRange(0, plane * 3, 114);
  for (var y = 0; y < frame.height; y++) {
    var from = y * frame.width * 4;
    var to = y * modelSize;
    for (var x = 0; x < frame.width; x++, from += 4, to++) {
      input[to] = frame.rgba[from + 2].toDouble();
      input[plane + to] = frame.rgba[from + 1].toDouble();
      input[plane * 2 + to] = frame.rgba[from].toDouble();
    }
  }
  return input;
}

/// Números de cada resposta do modelo: posição (4), certeza de ter algo (1) e os 80 tipos de objeto.
const _values = 85;

/// Pessoas na resposta do YOLOX, da mais certa para a menos, sem repetir a mesma pessoa.
List<PersonBox> decodePeople(Float32List output, Frame frame, {double minScore = 0.35, double maxOverlap = 0.5}) {
  final found = <PersonBox>[];
  var at = 0;
  for (final stride in const [8, 16, 32]) {
    final cells = modelSize ~/ stride;
    for (var row = 0; row < cells; row++) {
      for (var column = 0; column < cells; column++, at += _values) {
        // Pessoa é o primeiro dos tipos.
        final score = output[at + 4] * output[at + 5];
        if (score < minScore) continue;
        final x = (output[at] + column) * stride;
        final y = (output[at + 1] + row) * stride;
        final w = exp(output[at + 2]) * stride;
        final h = exp(output[at + 3]) * stride;
        found.add(
          PersonBox(
            (x - w / 2).clamp(0, frame.width).toDouble(),
            (y - h / 2).clamp(0, frame.height).toDouble(),
            (x + w / 2).clamp(0, frame.width).toDouble(),
            (y + h / 2).clamp(0, frame.height).toDouble(),
            score,
          ),
        );
      }
    }
  }
  found.sort((a, b) => b.score.compareTo(a.score));
  final kept = <PersonBox>[];
  for (final box in found) {
    if (box.width > 0 && box.height > 0 && kept.every((other) => other.overlap(box) < maxOverlap)) kept.add(box);
  }
  return kept;
}

/// Linha da porta, em partes da imagem (0 a 1), e o lado de dentro da loja.
class DoorLine {
  const DoorLine(this.a, this.b, {this.insideLeft = false});

  /// Linha deitada no meio, com a loja na parte de baixo.
  static const standard = DoorLine(Point(0.1, 0.5), Point(0.9, 0.5));

  final Point<double> a;
  final Point<double> b;

  /// Dentro da loja é à esquerda de quem vai de [a] para [b].
  final bool insideLeft;

  DoorLine flipped() => DoorLine(a, b, insideLeft: !insideLeft);

  Map<String, Object> toJson() => {
    'line': [a.x, a.y, b.x, b.y],
    'inside_left': insideLeft,
  };

  static DoorLine fromJson(Map<String, dynamic> json) {
    final line = [for (final value in json['line'] as List) (value as num).toDouble()];
    return DoorLine(Point(line[0], line[1]), Point(line[2], line[3]), insideLeft: json['inside_left'] as bool);
  }

  /// Distância do ponto até a linha, em pontos do quadro: positiva do lado de dentro.
  double inside(Point<double> point, Frame frame) {
    final ax = a.x * frame.width, ay = a.y * frame.height;
    final dx = b.x * frame.width - ax, dy = b.y * frame.height - ay;
    final length = sqrt(dx * dx + dy * dy);
    if (length == 0) return 0;
    final side = (dx * (point.y - ay) - dy * (point.x - ax)) / length;
    return insideLeft ? -side : side;
  }

  /// O caminho entre os dois pontos passa pela linha, e não ao lado dela.
  bool crossedBetween(Point<double> from, Point<double> to, Frame frame) {
    final before = inside(from, frame), after = inside(to, frame);
    if (before == after) return false;
    final part = before / (before - after);
    final x = from.x + (to.x - from.x) * part, y = from.y + (to.y - from.y) * part;
    final ax = a.x * frame.width, ay = a.y * frame.height;
    final dx = b.x * frame.width - ax, dy = b.y * frame.height - ay;
    final along = ((x - ax) * dx + (y - ay) * dy) / (dx * dx + dy * dy);
    return along >= -0.05 && along <= 1.05;
  }
}

enum Crossing { entered, left }

/// A mesma pessoa de um quadro para o outro.
class Track {
  Track(this.box, this.seenAt);

  PersonBox box;
  Duration seenAt;
  Point<double> _speed = const Point(0, 0);

  /// Quadros em que apareceu.
  int hits = 1;

  /// Onde a pessoa deve estar agora, pelo passo que vinha dando (por pouco tempo: depois disso é chute).
  PersonBox _expected(Duration now) => box.moved(_speed * (min((now - seenAt).inMilliseconds, 1200) / 1000));
}

/// Segue cada pessoa entre os quadros.
class PeopleTracker {
  PeopleTracker({this.patience = const Duration(milliseconds: 1200)});

  /// Tempo que uma pessoa pode sumir (atrás de outra, por exemplo) sem virar outra pessoa.
  final Duration patience;
  final tracks = <Track>[];

  void reset() => tracks.clear();

  /// Atualiza com as pessoas do quadro. [now] é o relógio do app, que só anda para a frente.
  /// Devolve quem sumiu de vez.
  List<Track> update(List<PersonBox> people, Duration now) {
    final lost = [
      for (final track in tracks)
        if (now - track.seenAt > patience) track,
    ];
    tracks.removeWhere(lost.contains);
    final pairs = <(double, Track, PersonBox)>[];
    for (final track in tracks) {
      final expected = track._expected(now);
      for (final box in people) {
        final away = expected.center.distanceTo(box.center) / max(expected.height, box.height);
        final overlap = expected.overlap(box);
        // Perto e de tamanho parecido: senão é outra pessoa.
        final size = min(expected.height, box.height) / max(expected.height, box.height);
        if ((overlap > 0.1 || away < 0.5) && size > 0.5) pairs.add((overlap - away, track, box));
      }
    }
    pairs.sort((x, y) => y.$1.compareTo(x.$1));
    final usedTracks = <Track>{}, usedBoxes = <PersonBox>{};
    for (final (_, track, box) in pairs) {
      if (usedTracks.contains(track) || usedBoxes.contains(box)) continue;
      usedTracks.add(track);
      usedBoxes.add(box);
      final seconds = (now - track.seenAt).inMilliseconds / 1000;
      if (seconds > 0) {
        final step = (box.center - track.box.center) * (1 / seconds);
        track._speed = track.hits == 1 ? step : track._speed * 0.5 + step * 0.5;
      }
      track
        ..box = box
        ..seenAt = now
        ..hits += 1;
    }
    for (final box in people) {
      if (!usedBoxes.contains(box)) tracks.add(Track(box, now));
    }
    return lost;
  }
}

/// Último ponto em que a pessoa estava claramente de um lado da linha, e se esse lado é o de dentro.
typedef _Side = ({Point<double> point, bool inside});

/// Diz quando cada pessoa cruza a linha.
class PeopleCounter {
  PeopleCounter(this.line);

  DoorLine line;
  final _tracker = PeopleTracker();
  final _sides = <Track, _Side>{};

  /// Quadros em que a pessoa precisa aparecer antes de contar: sombra e reflexo aparecem uma vez só.
  static const minHits = 3;

  /// Nova linha: ninguém cruza por causa da mudança.
  void changeLine(DoorLine value) {
    line = value;
    reset();
  }

  void reset() {
    _tracker.reset();
    _sides.clear();
  }

  List<Crossing> update(List<PersonBox> people, Frame frame, Duration now) {
    _tracker.update(people, now).forEach(_sides.remove);
    return [
      for (final track in _tracker.tracks)
        if (track.seenAt == now) ?_cross(track, frame),
    ];
  }

  Crossing? _cross(Track track, Frame frame) {
    final point = track.box.center;
    final distance = line.inside(point, frame);
    // Em cima da linha não é lado nenhum: quem para na porta e balança não conta várias vezes.
    if (distance.abs() < max(frame.width, frame.height) * 0.03) return null;
    final inside = distance > 0;
    final from = _sides[track];
    final crossed = from != null && inside != from.inside && line.crossedBetween(from.point, point, frame);
    if (crossed && track.hits < minHits) return null;
    _sides[track] = (point: point, inside: inside);
    if (!crossed) return null;
    return inside ? Crossing.entered : Crossing.left;
  }
}
