import 'dart:typed_data';

import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import 'counting.dart';

/// Acha as pessoas no quadro. Fica atrás desta interface para poder trocar de modelo.
abstract class PeopleDetector {
  Future<List<PersonBox>> detect(Frame frame);

  Future<void> close();
}

/// YOLOX-Nano (Megvii, Apache 2.0) rodando no próprio celular.
class YoloxDetector implements PeopleDetector {
  YoloxDetector._(this._session);

  final OrtSession _session;

  static Future<YoloxDetector> open() async => YoloxDetector._(await OnnxRuntime().createSessionFromAsset('assets/model/yolox_nano.onnx'));

  @override
  Future<List<PersonBox>> detect(Frame frame) async {
    final tensor = await OrtValue.fromList(modelInput(frame), const [1, 3, modelSize, modelSize]);
    try {
      final output = (await _session.run({'images': tensor})).values.single;
      try {
        final values = await output.asFlattenedList();
        return decodePeople(Float32List.fromList([for (final v in values) (v as num).toDouble()]), frame);
      } finally {
        await output.dispose();
      }
    } finally {
      await tensor.dispose();
    }
  }

  @override
  Future<void> close() => _session.close();
}
