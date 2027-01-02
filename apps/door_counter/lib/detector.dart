import 'dart:typed_data';

import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

import 'counting.dart';
import 'pose.dart';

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

/// RTMPose-t (OpenMMLab, Apache 2.0) rodando no próprio celular.
class RtmPoseReader implements PoseReader {
  RtmPoseReader._(this._session);

  final OrtSession _session;

  static Future<RtmPoseReader> open() async => RtmPoseReader._(await OnnxRuntime().createSessionFromAsset('assets/model/rtmpose_t.onnx'));

  @override
  Future<Body> read(Frame frame, PersonBox person) async {
    final crop = PoseCrop(person);
    final tensor = await OrtValue.fromList(poseInput(frame, crop), const [1, 3, poseHeight, poseWidth]);
    try {
      final output = await _session.run({'input': tensor});
      try {
        Future<List<double>> values(String name) async => [for (final v in await output[name]!.asFlattenedList()) (v as num).toDouble()];
        return decodePose(await values('simcc_x'), await values('simcc_y'), crop);
      } finally {
        for (final value in output.values) {
          await value.dispose();
        }
      }
    } finally {
      await tensor.dispose();
    }
  }
}
