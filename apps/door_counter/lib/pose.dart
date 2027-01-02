import 'dart:math';
import 'dart:typed_data';

import 'counting.dart';

/// Contas da pose, sem câmera e sem tela: preparar a pessoa para o modelo, ler os pontos do corpo e
/// comparar com as poses cadastradas.

/// Entrada do modelo de pose, em pontos.
const poseWidth = 192;
const poseHeight = 256;

/// Pontos do corpo, na ordem do modelo. Esquerdo e direito são os da pessoa.
enum BodyPoint {
  nose,
  leftEye,
  rightEye,
  leftEar,
  rightEar,
  leftShoulder,
  rightShoulder,
  leftElbow,
  rightElbow,
  leftWrist,
  rightWrist,
  leftHip,
  rightHip,
  leftKnee,
  rightKnee,
  leftAnkle,
  rightAnkle,
}

/// Ligações desenhadas na tela.
const bones = [
  (BodyPoint.leftEar, BodyPoint.leftEye),
  (BodyPoint.rightEar, BodyPoint.rightEye),
  (BodyPoint.leftEye, BodyPoint.nose),
  (BodyPoint.rightEye, BodyPoint.nose),
  (BodyPoint.leftShoulder, BodyPoint.rightShoulder),
  (BodyPoint.leftShoulder, BodyPoint.leftElbow),
  (BodyPoint.rightShoulder, BodyPoint.rightElbow),
  (BodyPoint.leftElbow, BodyPoint.leftWrist),
  (BodyPoint.rightElbow, BodyPoint.rightWrist),
  (BodyPoint.leftShoulder, BodyPoint.leftHip),
  (BodyPoint.rightShoulder, BodyPoint.rightHip),
  (BodyPoint.leftHip, BodyPoint.rightHip),
  (BodyPoint.leftHip, BodyPoint.leftKnee),
  (BodyPoint.rightHip, BodyPoint.rightKnee),
  (BodyPoint.leftKnee, BodyPoint.leftAnkle),
  (BodyPoint.rightKnee, BodyPoint.rightAnkle),
];

/// Ponto lido, em pontos do quadro, e a certeza do modelo.
typedef Joint = ({Point<double> at, double score});

/// Abaixo disso o modelo está chutando.
const sureScore = 0.3;

class Body {
  const Body(this.joints);

  /// Na ordem de [BodyPoint].
  final List<Joint> joints;

  Joint operator [](BodyPoint point) => joints[point.index];

  bool sees(BodyPoint point) => this[point].score >= sureScore;
}

/// Recorte da pessoa: a caixa com folga, na proporção da entrada do modelo.
class PoseCrop {
  PoseCrop(PersonBox box) : center = box.center, width = max(box.width, box.height * poseWidth / poseHeight) * 1.25;

  final Point<double> center;
  final double width;

  double get _scale => width / poseWidth;

  /// Ponto do recorte (em pontos do modelo) no quadro.
  Point<double> toFrame(double x, double y) => Point(center.x + (x - poseWidth / 2) * _scale, center.y + (y - poseHeight / 2) * _scale);
}

/// Entrada do RTMPose: vermelho, verde e azul, normalizados como no treino do modelo.
Float32List poseInput(Frame frame, PoseCrop crop) {
  const plane = poseWidth * poseHeight;
  const mean = [123.675, 116.28, 103.53];
  const deviation = [58.395, 57.12, 57.375];
  final input = Float32List(plane * 3);
  for (var y = 0; y < poseHeight; y++) {
    for (var x = 0; x < poseWidth; x++) {
      final at = crop.toFrame(x.toDouble(), y.toDouble());
      final left = at.x.floor(), top = at.y.floor();
      final fx = at.x - left, fy = at.y - top;
      for (var color = 0; color < 3; color++) {
        // Fora do quadro é preto.
        double read(int px, int py) =>
            px < 0 || py < 0 || px >= frame.width || py >= frame.height ? 0 : frame.rgba[(py * frame.width + px) * 4 + color].toDouble();
        final value =
            (read(left, top) * (1 - fx) + read(left + 1, top) * fx) * (1 - fy) +
            (read(left, top + 1) * (1 - fx) + read(left + 1, top + 1) * fx) * fy;
        input[plane * color + y * poseWidth + x] = (value - mean[color]) / deviation[color];
      }
    }
  }
  return input;
}

/// Pontos do corpo na resposta do RTMPose: para cada ponto, a posição mais provável na largura e na
/// altura, em meios pontos do modelo.
Body decodePose(List<double> alongX, List<double> alongY, PoseCrop crop) {
  (int, double) best(List<double> values, int joint, int length) {
    var at = joint * length;
    for (var i = at + 1; i < (joint + 1) * length; i++) {
      if (values[i] > values[at]) at = i;
    }
    return (at - joint * length, values[at]);
  }

  return Body([
    for (var joint = 0; joint < BodyPoint.values.length; joint++)
      () {
        final (x, sureX) = best(alongX, joint, poseWidth * 2);
        final (y, sureY) = best(alongY, joint, poseHeight * 2);
        return (at: crop.toFrame(x / 2, y / 2), score: min(sureX, sureY));
      }(),
  ]);
}

/// Lê os pontos do corpo de uma pessoa. Fica atrás desta interface para poder trocar de modelo.
abstract class PoseReader {
  Future<Body> read(Frame frame, PersonBox person);
}

/// Posição dos braços, sem depender de onde a pessoa está nem do tamanho dela na imagem: cotovelos e
/// punhos, a partir do meio dos ombros.
class ArmShape {
  const ArmShape(this.points);

  /// Cotovelo esquerdo, cotovelo direito, punho esquerdo e punho direito.
  final List<Point<double>> points;

  static const _arms = [BodyPoint.leftElbow, BodyPoint.rightElbow, BodyPoint.leftWrist, BodyPoint.rightWrist];

  /// Null: ombros, cotovelos ou punhos não apareceram.
  static ArmShape? of(Body body) {
    if (!body.sees(BodyPoint.leftShoulder) || !body.sees(BodyPoint.rightShoulder) || !_arms.every(body.sees)) return null;
    final left = body[BodyPoint.leftShoulder].at, right = body[BodyPoint.rightShoulder].at;
    final middle = (left + right) * 0.5;
    var scale = left.distanceTo(right);
    // De lado, os ombros quase se juntam: o tronco dá o tamanho.
    if (body.sees(BodyPoint.leftHip) && body.sees(BodyPoint.rightHip)) {
      scale = max(scale, middle.distanceTo((body[BodyPoint.leftHip].at + body[BodyPoint.rightHip].at) * 0.5) * 0.7);
    }
    if (scale < 1) return null;
    return ArmShape([for (final arm in _arms) (body[arm].at - middle) * (1 / scale)]);
  }

  static ArmShape average(List<ArmShape> shapes) => ArmShape([
    for (var i = 0; i < _arms.length; i++)
      shapes.fold(const Point<double>(0, 0), (sum, shape) => sum + shape.points[i]) * (1 / shapes.length),
  ]);

  /// O quanto é parecido, de 0 a 1. O punho pesa mais: é ele que separa um braço cruzado de um solto.
  double likeness(ArmShape other) {
    const weights = [1.0, 1.0, 2.0, 2.0];
    var away = 0.0;
    for (var i = 0; i < weights.length; i++) {
      away += points[i].distanceTo(other.points[i]) * weights[i];
    }
    return (1 - away / 6).clamp(0, 1).toDouble();
  }

  List<double> toJson() => [
    for (final point in points) ...[point.x, point.y],
  ];

  static ArmShape fromJson(List<dynamic> json) {
    final v = [for (final value in json) (value as num).toDouble()];
    return ArmShape([for (var i = 0; i < 8; i += 2) Point(v[i], v[i + 1])]);
  }
}

/// Pose cadastrada.
typedef SavedPose = ({String name, ArmShape shape});

/// Parecida o bastante para dizer o nome.
const sameShape = 0.75;

/// As cadastradas, da mais parecida para a menos.
List<(SavedPose, double)> comparePoses(ArmShape shape, List<SavedPose> saved) =>
    [for (final pose in saved) (pose, shape.likeness(pose.shape))]..sort((a, b) => b.$2.compareTo(a.$2));

/// A pose reconhecida. Null: nenhuma parecida, ou duas tão parecidas que não dá para dizer qual.
SavedPose? recognize(List<(SavedPose, double)> compared) {
  if (compared.isEmpty || compared.first.$2 < sameShape) return null;
  if (compared.length > 1 && compared[0].$2 - compared[1].$2 < 0.05) return null;
  return compared.first.$1;
}
