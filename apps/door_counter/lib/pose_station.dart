import 'dart:math';

import 'package:flutter/material.dart';

import 'counting.dart';
import 'errors.dart';
import 'pose.dart';
import 'station.dart';

/// Calibrador de poses: mostra ao vivo os pontos do corpo que o celular lê, grava poses e diz quando as
/// reconhece. Guarda só as posições dos braços, sem imagem. Não entra nos números do atendimento.
class PoseStation extends Station {
  PoseStation(this._open);

  final Future<PoseReader> Function() _open;
  PoseReader? _reader;

  final saved = <SavedPose>[];
  Body? _body;
  List<(SavedPose, double)> _compared = const [];
  SavedPose? _recognized;

  /// Gravação em andamento: o nome, quando pediram e o que já foi lido.
  String? _recording;
  Duration? _askedAt;
  final _shapes = <ArmShape>[];
  String _countdown = '';
  bool _failed = false;

  /// Tempo para a pessoa se posicionar, e quanto dura a gravação.
  static const _ready = Duration(seconds: 5);
  static const _length = Duration(seconds: 2);
  static const _minShapes = 4;

  @override
  String get id => 'pose';
  @override
  String get title => 'Calibrar poses';
  @override
  bool get counts => false;
  @override
  Duration get pace => const Duration(milliseconds: 100);

  @override
  List<Point<double>> get handles => const [];
  @override
  void moveHandle(int index, Point<double> to) {}
  @override
  String get adjustLabel => '';
  @override
  String get summary => '${saved.length} poses';
  @override
  List<Widget> settings(BuildContext context, VoidCallback changed) => const [];

  void record(String name) {
    _recording = name;
    _askedAt = null;
    _shapes.clear();
    _failed = false;
  }

  /// A pessoa maior na imagem é a que está calibrando.
  @override
  Future<void> analyze(Frame frame, List<PersonBox> people) async {
    _body = null;
    if (people.isEmpty) return;
    final person = people.reduce((a, b) => a.width * a.height >= b.width * b.height ? a : b);
    final reader = _reader ??= await _open();
    _body = await reader.read(frame, person);
  }

  @override
  bool observe(List<PersonBox> people, Frame frame, Duration now, DateTime wall) {
    final body = _body;
    final shape = body == null ? null : ArmShape.of(body);
    _compared = shape == null ? const [] : comparePoses(shape, saved);
    _recognized = recognize(_compared);

    final name = _recording;
    if (name == null) return false;
    final passed = now - (_askedAt ??= now);
    if (passed < _ready) {
      _countdown = '${(_ready - passed).inSeconds + 1}';
      return false;
    }
    _countdown = 'GRAVANDO, FIQUE PARADO';
    if (shape != null) _shapes.add(shape);
    if (passed < _ready + _length) return false;
    _recording = null;
    _countdown = '';
    _failed = _shapes.length < _minShapes;
    if (_failed) return false;
    saved
      ..removeWhere((pose) => pose.name == name)
      ..add((name: name, shape: ArmShape.average(_shapes)));
    return true;
  }

  @override
  void restart() {
    _recording = null;
    _countdown = '';
  }

  @override
  void clear() {
    saved.clear();
    restart();
  }

  @override
  Map<String, Object> toJson() => {
    'poses': [
      for (final pose in saved) {'name': pose.name, 'arms': pose.shape.toJson()},
    ],
  };

  @override
  void restore(Map<String, dynamic> json) {
    saved
      ..clear()
      ..addAll([
        for (final pose in json['poses'] as List) (name: (pose as Map)['name'] as String, shape: ArmShape.fromJson(pose['arms'] as List)),
      ]);
  }

  @override
  void paint(Canvas canvas, Size size, Frame frame, List<PersonBox> people, {required bool editing}) {
    final body = _body;
    if (body != null) {
      final scale = size.width / frame.width;
      Offset at(BodyPoint point) => Offset(body[point].at.x * scale, body[point].at.y * scale);
      for (final (from, to) in bones) {
        if (!body.sees(from) || !body.sees(to)) continue;
        canvas
          ..drawLine(
            at(from),
            at(to),
            Paint()
              ..color = Colors.black54
              ..strokeWidth = 6,
          )
          ..drawLine(
            at(from),
            at(to),
            Paint()
              ..color = Colors.white
              ..strokeWidth = 3,
          );
      }
      for (final point in BodyPoint.values) {
        if (body.sees(point)) {
          canvas
            ..drawCircle(at(point), 7, Paint()..color = Colors.white)
            ..drawCircle(at(point), 5, Paint()..color = brand);
        } else {
          // Na dúvida: só o contorno, apagado.
          canvas.drawCircle(
            at(point),
            4,
            Paint()
              ..style = PaintingStyle.stroke
              ..color = Colors.white54,
          );
        }
      }
    }
    final text = _countdown.isNotEmpty ? _countdown : _recognized?.name;
    if (text != null) paintLabel(canvas, size, text, Offset(size.width / 2, 24), fontSize: 26);
  }

  @override
  Widget numbers(BuildContext context) => const SizedBox();

  @override
  Widget panel(BuildContext context, StationActions actions) {
    final body = _body;
    final failure = CounterError.poseNotSeen;
    String part(String name, BodyPoint left, BodyPoint right) =>
        '$name ${body!.sees(left) && body.sees(right)
            ? '✓'
            : body.sees(left) || body.sees(right)
            ? 'só um'
            : '✗'}';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleLarge),
        Text(
          body == null
              ? 'Ninguém na imagem'
              : [
                  part('Ombros', BodyPoint.leftShoulder, BodyPoint.rightShoulder),
                  part('Cotovelos', BodyPoint.leftElbow, BodyPoint.rightElbow),
                  part('Punhos', BodyPoint.leftWrist, BodyPoint.rightWrist),
                  part('Quadril', BodyPoint.leftHip, BodyPoint.rightHip),
                ].join('   '),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        if (_failed) Text('${failure.message} ${failure.action} (${failure.code})', textAlign: TextAlign.center),
        for (final pose in saved)
          Row(
            children: [
              Expanded(child: Text(pose == _recognized ? '► ${pose.name}' : pose.name)),
              Text(switch (_compared.where((item) => item.$1 == pose).firstOrNull) {
                final item? => '${(item.$2 * 100).round()}% parecida',
                null => '',
              }),
              IconButton(
                tooltip: 'Gravar ${pose.name} de novo',
                onPressed: _recording == null ? () => record(pose.name) : null,
                icon: const Icon(Icons.replay),
              ),
              IconButton(
                tooltip: 'Apagar ${pose.name}',
                onPressed: () {
                  saved.remove(pose);
                  actions.save();
                },
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
        if (saved.isEmpty) const Text('Nenhuma pose gravada ainda.', textAlign: TextAlign.center),
        const SizedBox(height: 8),
        FilledButton(onPressed: _recording == null ? () => _askName(context) : null, child: const Text('Gravar uma pose')),
        const SizedBox(height: 8),
        OutlinedButton(
          onPressed: () {
            front = !front;
            actions.save();
          },
          child: Text(front ? 'Usar a câmera de trás' : 'Usar a câmera da frente'),
        ),
        const SizedBox(height: 8),
        OutlinedButton(onPressed: actions.leave, child: const Text('Voltar')),
        const SizedBox(height: 8),
        Text(
          'São guardadas só as posições dos braços, sem imagem. As poses não entram nos números do atendimento.',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }

  Future<void> _askName(BuildContext context) async {
    var typed = '';
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Nome da pose'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              autofocus: true,
              maxLength: 30,
              decoration: const InputDecoration(hintText: 'Braço cruzado'),
              onChanged: (value) => typed = value,
              onSubmitted: (value) => Navigator.pop(context, value),
            ),
            const Text('Depois de tocar em Gravar, você tem 5 segundos para ficar na posição. Fique parado até terminar.'),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.pop(context, typed), child: const Text('Gravar')),
        ],
      ),
    );
    if (name != null && name.trim().isNotEmpty) record(name.trim());
  }
}
