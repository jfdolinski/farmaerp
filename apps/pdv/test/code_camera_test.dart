import 'package:farmaerp_pdv/scan/code_camera.dart';
import 'package:farmaerp_pdv/scan/scan_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'fake_code_camera.dart';

void main() {
  late FakeCodeCamera camera;
  late List<String> codes;
  late List<String> failures;
  String? choice;

  setUp(() {
    camera = FakeCodeCamera();
    codes = [];
    failures = [];
    choice = null;
  });

  Future<void> pump(WidgetTester tester, {bool withCamera = true, bool enabled = true}) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => withCamera
          ? CodeCameraScope(
              camera: camera,
              savedChoice: () => choice,
              onChoice: (id) => choice = id,
              onFailure: failures.add,
              child: child!,
            )
          : child!,
      home: Scaffold(body: TextField(decoration: InputDecoration(prefixIcon: ScanIcon(onCode: codes.add, enabled: enabled)))),
    ));
  }

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('scan-camera')));
    await tester.pumpAndSettle();
  }

  testWidgets('primeira vez: escolhe a câmera; a escolha fica guardada e a próxima abre direto', (tester) async {
    await pump(tester);
    await open(tester);
    expect(findText('Traseira'), findsOneWidget);
    expect(find.byKey(const Key('fake-camera')), findsNothing);

    await tester.tap(findText('Frontal'));
    await tester.pumpAndSettle();
    expect(camera.showing, 'front');
    expect(choice, 'front');

    camera.read('7890000000017');
    await tester.pumpAndSettle();
    expect(codes, ['7890000000017']);
    expect(find.byKey(const Key('scan-camera-dialog')), findsNothing);

    await open(tester);
    expect(find.byKey(const Key('fake-camera')), findsOneWidget);
    expect(camera.showing, 'front');
  });

  testWidgets('trocar a câmera guarda a nova escolha', (tester) async {
    choice = 'back';
    await pump(tester);
    await open(tester);
    expect(camera.showing, 'back');
    await tester.tap(find.byKey(const Key('scan-camera-swap')));
    await tester.pumpAndSettle();
    expect(camera.showing, 'front');
    expect(choice, 'front');
  });

  testWidgets('o mesmo código lido várias vezes entra uma vez só', (tester) async {
    choice = 'back';
    await pump(tester);
    await open(tester);
    camera
      ..read('123')
      ..read('123')
      ..read('456');
    await tester.pumpAndSettle();
    expect(codes, ['123']);
    expect(camera.signals, 1);
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('fechar sem ler não entrega nada', (tester) async {
    choice = 'back';
    await pump(tester);
    await open(tester);
    await tester.tap(find.byKey(const Key('scan-camera-close')));
    await tester.pumpAndSettle();
    expect(codes, isEmpty);
    expect(camera.closes, 1);
  });

  testWidgets('uma câmera só: abre sem perguntar e sem botão de trocar', (tester) async {
    camera.found = const [(id: 'webcam', label: 'Webcam')];
    await pump(tester);
    await open(tester);
    expect(camera.showing, 'webcam');
    expect(find.byKey(const Key('scan-camera-swap')), findsNothing);
  });

  testWidgets('câmera guardada que não existe mais: pergunta de novo', (tester) async {
    choice = 'antiga';
    await pump(tester);
    await open(tester);
    expect(find.byKey(const Key('scan-camera-option-0')), findsOneWidget);
  });

  testWidgets('mais de duas câmeras: trocar volta para a lista', (tester) async {
    camera.found = const [(id: 'a', label: 'A'), (id: 'b', label: 'B'), (id: 'c', label: 'C')];
    choice = 'a';
    await pump(tester);
    await open(tester);
    await tester.tap(find.byKey(const Key('scan-camera-swap')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('scan-camera-option-2')));
    await tester.pumpAndSettle();
    expect(choice, 'c');
    expect(camera.showing, 'c');
  });

  testWidgets('câmera que falha ou não existe avisa, registra o código e deixa tentar de novo', (tester) async {
    choice = 'back';
    await pump(tester);
    await open(tester);
    camera.fail();
    await tester.pumpAndSettle();
    expect(findTextContaining('A câmera não abriu.'), findsOneWidget);
    expect(failures, ['FA439']);

    camera.found = const [];
    await tester.tap(find.byKey(const Key('scan-camera-retry')));
    await tester.pumpAndSettle();
    expect(findTextContaining('Nenhuma câmera foi encontrada'), findsOneWidget);
    expect(failures, ['FA439', 'FA440']);

    camera.found = const [(id: 'back', label: 'Traseira'), (id: 'front', label: 'Frontal')];
    await tester.tap(find.byKey(const Key('scan-camera-retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fake-camera')), findsOneWidget);
  });

  testWidgets('sem câmera no aparelho é só o ícone; campo desligado não abre a câmera', (tester) async {
    await pump(tester, withCamera: false);
    expect(find.byKey(const Key('scan-camera')), findsNothing);
    expect(find.byIcon(Icons.qr_code_scanner), findsOneWidget);

    await pump(tester, enabled: false);
    expect(tester.widget<IconButton>(find.byKey(const Key('scan-camera'))).onPressed, isNull);
  });
}
