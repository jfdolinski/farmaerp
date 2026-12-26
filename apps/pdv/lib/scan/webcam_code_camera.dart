import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_lite_camera/flutter_lite_camera.dart';

import 'code_camera.dart';
import 'frame_decoder.dart';

/// Webcam do computador: abre, mostra e entrega as imagens. Os testes trocam por um dublê.
abstract class WebcamDevice {
  Future<List<String>> names();

  /// Abre a câmera da posição [index] de [names].
  Future<bool> open(int index);
  Future<CodeFrame?> capture();
  Widget preview();
  Future<void> close();
}

/// Webcam pelo flutter_lite_camera (o mesmo do rosto: os dois não podem usar a câmera juntos).
class LiteWebcamDevice implements WebcamDevice {
  final _camera = FlutterLiteCamera();
  int? _texture;
  double _ratio = 16 / 9;

  @override
  Future<List<String>> names() => _camera.getDeviceList();

  @override
  Future<bool> open(int index) async {
    await close();
    try {
      // Abrir pode falhar só pelo tamanho da imagem: pedir outro tamanho resolve.
      final opened = await _camera.open(index);
      // Barras finas somem em 640 x 480, o tamanho em que a câmera abre.
      final sized = await _camera.setResolution(1280, 720);
      if (opened || sized) {
        final width = await _camera.getWidth();
        final height = await _camera.getHeight();
        if (width > 0 && height > 0) _ratio = width / height;
        _texture = await _camera.startPreview();
        return true;
      }
    } on Object {
      // Cai na soltura abaixo.
    }
    // Não ficou com a câmera pela metade: outro programa ou o rosto podem precisar dela.
    await _camera.release();
    return false;
  }

  @override
  Future<CodeFrame?> capture() async {
    if (_texture == null) return null;
    try {
      final frame = await _camera.captureFrame();
      final width = frame['width'] as int? ?? 0;
      final height = frame['height'] as int? ?? 0;
      final data = frame['data'];
      if (width <= 0 || height <= 0 || data is! Uint8List) return null;
      return (width: width, height: height, rgb: data);
    } on Object {
      return null;
    }
  }

  @override
  Widget preview() {
    final texture = _texture;
    if (texture == null) return const SizedBox.shrink();
    return Center(child: AspectRatio(aspectRatio: _ratio, child: _camera.buildPreview(texture)));
  }

  @override
  Future<void> close() async {
    if (_texture == null) return;
    _texture = null;
    await _camera.stopPreview();
    // O tamanho fica valendo para a próxima abertura: devolve o que o rosto usa.
    await _camera.setResolution(640, 480);
    await _camera.release();
  }
}

/// Webcam lendo códigos no Windows. Antes de usar, pega emprestada a câmera que o rosto deixa ligada
/// ([lend]); ao fechar a janela, devolve ([giveBack]).
class WebcamCodeCamera implements CodeCamera {
  WebcamCodeCamera({required this.device, this.lend, this.giveBack, Future<FoundCode?> Function(CodeFrame frame)? decode})
    : _decode = decode ?? ((frame) => compute(decodeCodeFrame, frame));

  final WebcamDevice device;
  final Future<void> Function()? lend;
  final Future<void> Function()? giveBack;
  final Future<FoundCode?> Function(CodeFrame frame) _decode;

  List<String> _ids = const [];

  /// A câmera é uma só: abrir, trocar, fechar e devolver entram em fila.
  Future<void> _queue = Future.value();

  Future<T> _next<T>(Future<T> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  Future<List<CameraOption>> cameras() => _next(() async {
    await lend?.call();
    final names = await device.names();
    // Duas câmeras do mesmo modelo têm o mesmo nome.
    final seen = <String, int>{};
    _ids = [
      for (final name in names)
        () {
          final label = name.trim().isEmpty ? 'Câmera' : name.trim();
          final count = seen[label] = (seen[label] ?? 0) + 1;
          return count == 1 ? label : '$label ($count)';
        }(),
    ];
    return [for (final id in _ids) (id: id, label: id)];
  });

  @override
  Widget view({required String id, required ValueChanged<String> onCode, required VoidCallback onFailure}) =>
      _WebcamView(camera: this, id: id, onCode: onCode, onFailure: onFailure);

  @override
  void signalRead() => unawaited(SystemSound.play(SystemSoundType.alert));

  @override
  void closed() => unawaited(
    _next(() async {
      try {
        await device.close();
      } finally {
        await giveBack?.call();
      }
    }).catchError((Object _) {}),
  );
}

class _WebcamView extends StatefulWidget {
  const _WebcamView({required this.camera, required this.id, required this.onCode, required this.onFailure});

  final WebcamCodeCamera camera;
  final String id;
  final ValueChanged<String> onCode;
  final VoidCallback onFailure;

  @override
  State<_WebcamView> createState() => _WebcamViewState();
}

class _WebcamViewState extends State<_WebcamView> {
  /// Imagens seguidas sem resposta até desistir (a câmera leva um tempo para acender).
  static const _patience = 50;
  static const _pause = Duration(milliseconds: 100);

  /// Muda quando a câmera é trocada ou a tela fecha: a leitura antiga para.
  int _turn = 0;
  bool _open = false;

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  @override
  void didUpdateWidget(_WebcamView old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id) unawaited(_run());
  }

  @override
  void dispose() {
    _turn += 1;
    final camera = widget.camera;
    unawaited(camera._next(camera.device.close).catchError((Object _) {}));
    super.dispose();
  }

  Future<void> _run() async {
    final turn = _turn += 1;
    final camera = widget.camera;
    _open = false;
    bool current() => mounted && turn == _turn;

    bool opened;
    try {
      opened = await camera._next(() async => current() && await camera.device.open(camera._ids.indexOf(widget.id)));
    } on Object {
      opened = false;
    }
    if (!current()) return;
    if (!opened) return widget.onFailure();
    setState(() => _open = true);

    var missed = 0;
    String? last;
    while (current()) {
      final frame = await camera.device.capture();
      if (!current()) return;
      if (frame == null) {
        missed += 1;
        if (missed >= _patience) return widget.onFailure();
      } else {
        missed = 0;
        FoundCode? found;
        try {
          found = await camera._decode(frame);
        } on Object {
          found = null;
        }
        if (!current()) return;
        if (found != null) {
          // Imagem borrada pode dar um código de barras errado: só vale o que se repete.
          if (found.matrix || found.text == last) return widget.onCode(found.text);
          last = found.text;
        }
      }
      await Future<void>.delayed(_pause);
    }
  }

  @override
  Widget build(BuildContext context) => _open ? widget.camera.device.preview() : const SizedBox.expand();
}
