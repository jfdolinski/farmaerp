import 'dart:typed_data';

import 'package:barcode/barcode.dart';
import 'package:farmaerp_pdv/face/face_service.dart';
import 'package:farmaerp_pdv/scan/code_camera.dart';
import 'package:farmaerp_pdv/scan/frame_decoder.dart';
import 'package:farmaerp_pdv/scan/scan_dialog.dart';
import 'package:farmaerp_pdv/scan/webcam_code_camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'face_test.dart' show FakeCamera, FakeEngine;

/// Imagem de webcam com o código desenhado no meio, sobre fundo cinza claro.
CodeFrame photo(Barcode barcode, String text, {double width = 420, double height = 160, bool upright = false}) {
  const w = 1280, h = 720;
  final rgb = Uint8List(w * h * 3)..fillRange(0, w * h * 3, 225);
  final left = (w - width) / 2, top = (h - height) / 2;
  for (final element in barcode.make(text, width: width, height: height, drawText: false)) {
    if (element is! BarcodeBar || !element.black) continue;
    for (var y = (top + element.top).round(); y < (top + element.top + element.height).round(); y += 1) {
      for (var x = (left + element.left).round(); x < (left + element.left + element.width).round(); x += 1) {
        final p = (y * w + x) * 3;
        rgb[p] = rgb[p + 1] = rgb[p + 2] = 40;
      }
    }
  }
  if (!upright) return (width: w, height: h, rgb: rgb);
  final turned = Uint8List(rgb.length);
  for (var y = 0; y < h; y += 1) {
    for (var x = 0; x < w; x += 1) {
      turned.setRange((x * h + h - 1 - y) * 3, (x * h + h - 1 - y) * 3 + 3, rgb, (y * w + x) * 3);
    }
  }
  return (width: h, height: w, rgb: turned);
}

class FakeWebcam implements WebcamDevice {
  FakeWebcam(this.events, {this.found = const ['Webcam'], this.opens = true});

  final List<String> events;
  final List<String> found;
  final bool opens;
  bool delivers = true;

  @override
  Future<List<String>> names() async => found;

  @override
  Future<bool> open(int index) async {
    events.add('abre $index');
    return opens;
  }

  @override
  Future<CodeFrame?> capture() async => delivers ? (width: 1, height: 1, rgb: Uint8List(3)) : null;

  @override
  Widget preview() => const SizedBox.expand(key: Key('webcam'));

  @override
  Future<void> close() async => events.add('fecha');
}

void main() {
  group('leitura da imagem', () {
    test('códigos de produto, do cupom e da promissória, e QR Code', () {
      expect(decodeCodeFrame(photo(Barcode.ean13(), '7891234567895')), (text: '7891234567895', matrix: false));
      expect(decodeCodeFrame(photo(Barcode.ean8(), '12345670')), (text: '12345670', matrix: false));
      expect(decodeCodeFrame(photo(Barcode.upcA(), '036000291452')), (text: '036000291452', matrix: false));
      expect(decodeCodeFrame(photo(Barcode.code128(), '3-000123')), (text: '3-000123', matrix: false));
      expect(decodeCodeFrame(photo(Barcode.code128(), '3*7891234567895', width: 600)), (text: '3*7891234567895', matrix: false));
      expect(decodeCodeFrame(photo(Barcode.qrCode(), 'V42', width: 300, height: 300)), (text: 'V42', matrix: true));
    });

    test('código em pé também é lido', () {
      expect(decodeCodeFrame(photo(Barcode.ean13(), '7891234567895', upright: true))?.text, '7891234567895');
    });

    test('imagem sem código ou incompleta não lê nada', () {
      expect(decodeCodeFrame((width: 640, height: 480, rgb: Uint8List(640 * 480 * 3))), isNull);
      expect(decodeCodeFrame((width: 640, height: 480, rgb: Uint8List(10))), isNull);
    });
  });

  group('janela', () {
    late List<String> events;
    late List<String> failures;
    late List<String?> results;

    Future<void> open(WidgetTester tester, FakeWebcam webcam, {List<FoundCode?> script = const [], String? saved}) async {
      var next = 0;
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final camera = WebcamCodeCamera(
        device: webcam,
        lend: () async => events.add('empresta'),
        giveBack: () async => events.add('devolve'),
        decode: (_) async => next < script.length ? script[next++] : null,
      );
      late BuildContext context;
      await tester.pumpWidget(MaterialApp(
        builder: (_, child) => CodeCameraScope(camera: camera, savedChoice: () => saved, onChoice: (_) {}, onFailure: failures.add, child: child!),
        home: Builder(builder: (inner) {
          context = inner;
          return const SizedBox.shrink();
        }),
      ));
      showCodeCamera(context).then(results.add);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    setUp(() {
      events = [];
      failures = [];
      results = [];
    });

    testWidgets('código de barras vale quando se repete; a câmera fecha e volta para o rosto', (tester) async {
      await open(tester, FakeWebcam(events), script: const [
        (text: '111', matrix: false),
        null,
        (text: '222', matrix: false),
        (text: '222', matrix: false),
      ]);
      for (var i = 0; i < 10; i += 1) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();
      expect(results, ['222']);
      expect(events.take(2), ['empresta', 'abre 0']);
      expect(events.last, 'devolve');
      expect(events[events.length - 2], 'fecha');
    });

    testWidgets('QR Code vale na primeira', (tester) async {
      await open(tester, FakeWebcam(events), script: const [(text: 'V42', matrix: true)]);
      await tester.pumpAndSettle();
      expect(results, ['V42']);
    });

    testWidgets('duas webcams do mesmo modelo são duas escolhas, e abre a escolhida', (tester) async {
      await open(tester, FakeWebcam(events, found: const ['HD', 'HD']), saved: 'HD (2)');
      expect(events, contains('abre 1'));
      await tester.tap(find.byKey(const Key('scan-camera-swap')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(events.last, 'abre 0');
      await tester.tap(find.byKey(const Key('scan-camera-close')));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 200));
      expect(events.last, 'devolve');
    });

    testWidgets('webcam que não abre ou para de mandar imagem avisa', (tester) async {
      await open(tester, FakeWebcam(events, opens: false));
      expect(failures, ['FA439']);
      await tester.tap(find.byKey(const Key('scan-camera-close')));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 200));

      await open(tester, FakeWebcam(events)..delivers = false);
      for (var i = 0; i < 55; i += 1) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(failures, ['FA439', 'FA439']);
      await tester.tap(find.byKey(const Key('scan-camera-close')));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 200));
      expect(events.last, 'devolve');
    });

    testWidgets('sem webcam avisa e devolve a câmera ao fechar', (tester) async {
      await open(tester, FakeWebcam(events, found: const []));
      expect(failures, ['FA440']);
      await tester.tap(find.byKey(const Key('scan-camera-close')));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 200));
      expect(events, ['empresta', 'fecha', 'devolve']);
    });
  });

  group('rosto empresta a câmera', () {
    test('ligada: solta; quem pede o rosto nesse meio tempo espera a câmera voltar', () async {
      final face = FaceService(camera: FakeCamera.new, engine: () async => FakeEngine(const []));
      await face.start();
      expect(face.ready, isTrue);
      await face.lendCamera();
      expect(face.camera, isNull);
      var answered = false;
      final asked = face.start().whenComplete(() => answered = true);
      await Future<void>.delayed(Duration.zero);
      expect(answered, isFalse);
      expect(face.unavailable, isFalse);
      await face.returnCamera();
      expect(await asked, isTrue);
      expect(face.ready, isTrue);
    });

    test('desligada: continua desligada, sem carregar o motor', () async {
      var engines = 0;
      final face = FaceService(camera: FakeCamera.new, engine: () async {
        engines += 1;
        return FakeEngine(const []);
      });
      await face.lendCamera();
      await face.returnCamera();
      expect(face.camera, isNull);
      expect(engines, 0);
    });
  });
}
