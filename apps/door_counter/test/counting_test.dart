import 'dart:math';
import 'dart:typed_data';

import 'package:door_counter_app/counting.dart';
import 'package:flutter_test/flutter_test.dart';

final frame = Frame(416, 312, Uint8List(416 * 312 * 4));

/// Pessoa em pé com o meio do corpo neste ponto.
PersonBox at(double x, double y) => PersonBox(x - 30, y - 75, x + 30, y + 75, 0.9);

/// Passa os quadros a 8 por segundo e devolve os cruzamentos.
List<Crossing> walk(PeopleCounter counter, List<List<PersonBox>> frames) {
  final all = <Crossing>[];
  for (var i = 0; i < frames.length; i++) {
    all.addAll(counter.update(frames[i], frame, Duration(milliseconds: _time += 125)));
  }
  return all;
}

var _time = 0;

/// Caminhada em linha reta, em 10 passos.
List<PersonBox> path(double x1, double y1, double x2, double y2) => [
  for (var i = 0; i < 10; i++) at(x1 + (x2 - x1) * i / 9, y1 + (y2 - y1) * i / 9),
];

void main() {
  late PeopleCounter counter;
  setUp(() => counter = PeopleCounter(DoorLine.standard));

  test('de fora para dentro é entrada; de dentro para fora, saída', () {
    expect(
      walk(counter, [
        for (final p in path(200, 60, 200, 260)) [p],
      ]),
      [Crossing.entered],
    );
    expect(
      walk(counter, [
        for (final p in path(200, 260, 200, 60)) [p],
      ]),
      [Crossing.left],
    );
  });

  test('com o lado trocado, a entrada vira saída', () {
    counter.changeLine(DoorLine.standard.flipped());
    expect(
      walk(counter, [
        for (final p in path(200, 60, 200, 260)) [p],
      ]),
      [Crossing.left],
    );
  });

  test('linha em pé também conta', () {
    counter.changeLine(const DoorLine(Point(0.5, 0), Point(0.5, 1)));
    // De cima para baixo, a direita de quem anda na linha é o lado esquerdo da imagem.
    expect(
      walk(counter, [
        for (final p in path(330, 150, 80, 150)) [p],
      ]),
      [Crossing.entered],
    );
  });

  test('quem passa ao lado da linha ou não chega a cruzar não conta', () {
    counter.changeLine(const DoorLine(Point(0.5, 0.5), Point(0.9, 0.5)));
    expect(
      walk(counter, [
        for (final p in path(60, 60, 60, 260)) [p],
      ]),
      isEmpty,
    );
    expect(
      walk(counter, [
        for (final p in path(300, 20, 300, 130)) [p],
        for (final p in path(300, 130, 300, 20)) [p],
      ]),
      isEmpty,
    );
  });

  test('parado em cima da linha, balançando, conta uma vez só', () {
    final frames = [
      for (final p in path(200, 60, 200, 156)) [p],
      for (var i = 0; i < 20; i++) [at(200, i.isEven ? 150 : 163)],
      for (final p in path(200, 160, 200, 260)) [p],
    ];
    expect(walk(counter, frames), [Crossing.entered]);
  });

  test('duas pessoas lado a lado e duas em sentidos contrários', () {
    final down = path(120, 60, 120, 260);
    expect(
      walk(counter, [
        for (var i = 0; i < 10; i++) [down[i], path(300, 60, 300, 260)[i]],
      ]),
      [Crossing.entered, Crossing.entered],
    );
    counter.reset();
    final crossed = walk(counter, [
      for (var i = 0; i < 10; i++) [down[i], path(300, 260, 300, 60)[i]],
    ]);
    expect(crossed, unorderedEquals([Crossing.entered, Crossing.left]));
  });

  test('quem some por alguns quadros continua a mesma pessoa; sumiu de vez, não conta', () {
    final steps = path(200, 60, 200, 260);
    expect(
      walk(counter, [
        for (var i = 0; i < 10; i++) i == 4 || i == 5 ? <PersonBox>[] : [steps[i]],
      ]),
      [Crossing.entered],
    );
    counter.reset();
    expect(
      walk(counter, [
        for (var i = 0; i < 4; i++) [steps[i]],
        for (var i = 0; i < 20; i++) <PersonBox>[],
        [steps[9]],
      ]),
      isEmpty,
    );
  });

  test('sombra que aparece em dois quadros, um de cada lado, não conta', () {
    expect(
      walk(counter, [
        [at(200, 130)],
        [at(200, 180)],
      ]),
      isEmpty,
    );
  });

  test('a linha guardada volta igual', () {
    final line = const DoorLine(Point(0.2, 0.3), Point(0.7, 0.8), insideLeft: true);
    final back = DoorLine.fromJson(line.toJson());
    expect([back.a, back.b, back.insideLeft], [line.a, line.b, true]);
  });

  group('modelo', () {
    test('a entrada tem as cores na ordem do YOLOX e a sobra em cinza', () {
      final small = Frame(2, 1, Uint8List.fromList([10, 20, 30, 255, 40, 50, 60, 255]));
      final input = modelInput(small);
      const plane = modelSize * modelSize;
      expect([input[0], input[1], input[2]], [30, 60, 114]);
      expect([input[plane], input[plane * 2]], [20, 10]);
      expect(input.length, plane * 3);
    });

    test('a resposta vira caixas de pessoas, sem repetir e sem outros objetos', () {
      final output = Float32List(3549 * 85);
      void put(int cell, double score, {int type = 0}) {
        final at = cell * 85;
        output[at + 2] = log(10);
        output[at + 3] = log(20);
        output[at + 4] = score;
        output[at + 5 + type] = 1;
      }

      // Primeira grade (52 por 52, passo 8): linha 15, coluna 20.
      put(15 * 52 + 20, 0.9);
      put(15 * 52 + 21, 0.8); // A mesma pessoa.
      put(15 * 52 + 45, 0.9, type: 2); // Um carro.
      put(15 * 52 + 5, 0.2); // Dúvida demais.
      final people = decodePeople(output, frame);
      expect(people, hasLength(1));
      expect([people.single.left, people.single.top, people.single.right, people.single.bottom].map((v) => v.round()), [120, 40, 200, 200]);
      // As grades seguintes começam onde a anterior acaba.
      final second = Float32List(3549 * 85);
      second[(52 * 52 + 26 * 26) * 85 + 4] = 1;
      second[(52 * 52 + 26 * 26) * 85 + 5] = 1;
      expect(decodePeople(second, frame).single.right, 16);
    });
  });
}
