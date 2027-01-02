import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:door_counter_app/counting.dart';
import 'package:door_counter_app/pose.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pessoa de frente: ombros em y = 0, com 40 de largura, e os quatro pontos dos braços.
Body body(List<(double, double)> arms, {double size = 1, double x = 0, double unsure = 1}) => Body([
  for (final point in BodyPoint.values)
    () {
      final (px, py) = switch (point) {
        BodyPoint.leftShoulder => (20.0, 0.0),
        BodyPoint.rightShoulder => (-20.0, 0.0),
        BodyPoint.leftElbow => arms[0],
        BodyPoint.rightElbow => arms[1],
        BodyPoint.leftWrist => arms[2],
        BodyPoint.rightWrist => arms[3],
        BodyPoint.leftHip => (14.0, 60.0),
        BodyPoint.rightHip => (-14.0, 60.0),
        _ => (0.0, -30.0),
      };
      return (at: Point(px * size + x, py * size + 100), score: point == BodyPoint.leftWrist ? 0.9 * unsure : 0.9);
    }(),
]);

const down = [(24.0, 30.0), (-24.0, 30.0), (26.0, 58.0), (-26.0, 58.0)];
const crossed = [(26.0, 30.0), (-26.0, 30.0), (-14.0, 22.0), (14.0, 24.0)];
const open = [(50.0, 0.0), (-50.0, 0.0), (80.0, 0.0), (-80.0, 0.0)];
const raised = [(28.0, -28.0), (-28.0, -28.0), (26.0, -58.0), (-26.0, -58.0)];

void main() {
  final saved = <SavedPose>[
    for (final (name, arms) in [('Cruzado', crossed), ('Aberto', open), ('Levantado', raised), ('Solto', down)])
      (name: name, shape: ArmShape.of(body(arms))!),
  ];
  SavedPose? read(Body who) => recognize(comparePoses(ArmShape.of(who)!, saved));

  test('reconhece a pose de longe, de perto e em outro lugar, mesmo um pouco diferente', () {
    final random = Random(7);
    for (final pose in [('Cruzado', crossed), ('Aberto', open), ('Levantado', raised), ('Solto', down)]) {
      for (final size in [0.5, 1.0, 2.5]) {
        final loose = [for (final (x, y) in pose.$2) (x + random.nextDouble() * 8 - 4, y + random.nextDouble() * 8 - 4)];
        expect(read(body(loose, size: size, x: 200))?.name, pose.$1);
      }
    }
  });

  test('posição que ninguém gravou, ou entre duas gravadas, não recebe nome', () {
    expect(read(body([(40, 20), (-24, 30), (70, 40), (-10, -60)])), isNull);
    final twins = [saved.first, (name: 'Cruzado 2', shape: saved.first.shape)];
    expect(recognize(comparePoses(saved.first.shape, twins)), isNull);
    expect(recognize(const []), isNull);
  });

  test('sem ver um dos punhos, não compara', () => expect(ArmShape.of(body(crossed, unsure: 0.1)), isNull));

  test('a pose guardada volta igual', () {
    final shape = saved.first.shape;
    expect(ArmShape.fromJson(jsonDecode(jsonEncode(shape.toJson())) as List).points, shape.points);
  });

  test('o recorte tem a proporção do modelo, com folga, e a resposta volta para o lugar certo no quadro', () {
    final crop = PoseCrop(const PersonBox(100, 50, 160, 210, 0.9));
    expect(crop.width, closeTo(150, 0.01));
    expect(crop.toFrame(96, 128), const Point(130.0, 130.0));
    final x = List.filled(17 * 384, 0.0), y = List.filled(17 * 512, 0.0);
    final wrist = BodyPoint.leftWrist.index;
    x[wrist * 384 + 0] = 0.8;
    y[wrist * 512 + 256] = 0.6;
    final read = decodePose(x, y, crop)[BodyPoint.leftWrist];
    expect(read.at.x, closeTo(130 - 75, 0.01));
    expect(read.at.y, closeTo(130, 0.01));
    expect(read.score, 0.6);
  });

  test('a entrada é vermelho, verde e azul, normalizados, com preto fora do quadro', () {
    final frame = Frame(200, 200, Uint8List(200 * 200 * 4)..fillRange(0, 200 * 200 * 4, 255));
    final input = poseInput(frame, PoseCrop(const PersonBox(100, 20, 200, 180, 0.9)));
    const plane = poseWidth * poseHeight, middle = 128 * poseWidth + 96;
    expect(input[middle], closeTo((255 - 123.675) / 58.395, 0.001));
    expect(input[plane * 2 + middle], closeTo((255 - 103.53) / 57.375, 0.001));
    expect(input[128 * poseWidth + 191], closeTo(-123.675 / 58.395, 0.001));
  });
}
