import 'dart:convert';
import 'dart:math';

import 'package:door_counter_app/app.dart';
import 'package:door_counter_app/counting.dart';
import 'package:door_counter_app/detector.dart';
import 'package:door_counter_app/device.dart';
import 'package:door_counter_app/pose.dart';
import 'package:door_counter_app/station.dart';
import 'package:door_counter_app/updater.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeDevice implements Device {
  String? saved;
  PlatformException? error;
  bool front = false;
  bool dimmed = false;

  @override
  Future<void> dim(bool value) async => dimmed = value;

  @override
  Future<Frame> nextFrame({bool front = false}) async {
    this.front = front;
    if (error case final error?) throw error;
    return Frame(416, 312, Uint8List(416 * 312 * 4));
  }

  @override
  Future<String?> load() async => saved;

  @override
  Future<void> save(String value) async => saved = value;
}

/// Uma pessoa que desce a imagem, um passo por quadro, e some.
class FakeDetector implements PeopleDetector {
  double y = 40;

  @override
  Future<List<PersonBox>> detect(Frame frame) async {
    y += 20;
    return y > 280 ? const [] : [PersonBox(170, y - 75, 230, y + 75, 0.9)];
  }

  @override
  Future<void> close() async {}
}

/// De frente, com os braços cruzados ou abertos.
class FakePose implements PoseReader {
  static bool crossed = true;
  static bool hidden = false;

  @override
  Future<Body> read(Frame frame, PersonBox person) async {
    const open = [(60.0, 100.0), (60.0, 100.0), (0.0, 100.0), (200.0, 100.0)];
    const closed = [(70.0, 130.0), (130.0, 130.0), (120.0, 110.0), (80.0, 110.0)];
    final arms = crossed ? closed : open;
    return Body([
      for (final point in BodyPoint.values)
        switch (point) {
          BodyPoint.leftShoulder => (at: const Point(75, 90), score: 0.9),
          BodyPoint.rightShoulder => (at: const Point(125, 90), score: 0.9),
          BodyPoint.leftElbow ||
          BodyPoint.rightElbow ||
          BodyPoint.leftWrist ||
          BodyPoint.rightWrist => (at: Point(arms[point.index - 7].$1, arms[point.index - 7].$2), score: hidden ? 0.1 : 0.9),
          _ => (at: const Point(100, 60), score: 0.1),
        },
    ]);
  }
}

/// Sempre a mesma pessoa, parada.
class StillDetector implements PeopleDetector {
  @override
  Future<List<PersonBox>> detect(Frame frame) async => const [PersonBox(50, 50, 150, 250, 0.9)];

  @override
  Future<void> close() async {}
}

class FakeUpdater implements AppUpdater {
  ReadyUpdate? ready;
  bool installs = true;
  final installed = <String>[];

  @override
  Future<ReadyUpdate?> fetch() async => ready;

  @override
  Future<void> install(ReadyUpdate update) async {
    if (!installs) throw PlatformException(code: 'install');
    installed.add(update.version);
  }
}

/// Deixa passar [frames] quadros; a imagem é montada fora do relógio do teste.
Future<void> run(WidgetTester tester, int frames) async {
  for (var i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pump(const Duration(milliseconds: 120));
  }
}

String number(WidgetTester tester, String key) => '${tester.widget<BigNumber>(find.byKey(ValueKey(key))).value}';

/// Celular que já contava na porta, na versão que só tinha essa função.
const doorState = '{"line":[0.1,0.5,0.9,0.5],"inside_left":false,"entered":0,"left":0,"since":"2027-01-02T10:00:00"}';

void main() {
  testWidgets('conta a entrada, guarda e volta igual ao abrir de novo; contagem nova zera', (tester) async {
    final device = FakeDevice()..saved = doorState;
    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => FakeDetector(), openPose: () async => FakePose()));
    await run(tester, 40);
    expect([number(tester, 'entered'), number(tester, 'left')], ['1', '0']);

    await tester.pumpWidget(const SizedBox());
    await run(tester, 2);
    await tester.pumpWidget(
      CounterApp(device: device, openDetector: () async => FakeDetector()..y = 400, openPose: () async => FakePose()),
    );
    await run(tester, 5);
    expect(number(tester, 'entered'), '1');

    await tester.tap(find.text('Começar contagem nova'));
    await run(tester, 4);
    await tester.tap(find.text('Começar do zero'));
    await run(tester, 4);
    expect(number(tester, 'entered'), '0');
    expect(device.saved, contains('"entered":0'));
    await tester.pumpWidget(const SizedBox());
    await run(tester, 4);
  });

  testWidgets('ajustando a linha nada é contado; trocar o lado fica guardado', (tester) async {
    final device = FakeDevice()..saved = doorState;
    await tester.pumpWidget(
      CounterApp(device: device, openDetector: () async => FakeDetector()..y = -400, openPose: () async => FakePose()),
    );
    await run(tester, 3);
    await tester.tap(find.text('Ajustar a linha'));
    await run(tester, 2);
    await tester.tap(find.text('Trocar o lado de dentro'));
    await run(tester, 2);
    await tester.tap(find.text('Pronto, contar'));
    await run(tester, 2);
    expect(device.saved, contains('"inside_left":true'));
    await tester.pumpWidget(const SizedBox());
    await run(tester, 4);
  });

  testWidgets('versão nova aparece com o botão de instalar; se o Android não abrir, diz o que fazer', (tester) async {
    final updater = FakeUpdater();
    final app = CounterApp(
      device: FakeDevice()..saved = doorState,
      openDetector: () async => FakeDetector(),
      openPose: () async => FakePose(),
      updater: updater,
      version: '0.1.2',
    );
    await tester.pumpWidget(app);
    await run(tester, 3);
    expect(find.text('Instalar agora'), findsNothing);
    expect(find.textContaining('Versão 0.1.2.'), findsOneWidget);
    // O celular fica ligado na parede: a procura se repete.
    updater.ready = (version: '0.1.3', path: '/cache/update/suri-contador-0.1.3.apk');
    await tester.pump(const Duration(hours: 3));
    await run(tester, 3);
    // Um minuto sem toque apaga a tela.
    await tester.tap(find.text('Contando. Toque para ver.'));
    await run(tester, 3);
    expect(find.text('Versão 0.1.3 pronta para instalar'), findsOneWidget);
    updater.installs = false;
    await tester.tap(find.text('Instalar agora'));
    await run(tester, 2);
    expect(find.textContaining('FA472'), findsOneWidget);
    updater.installs = true;
    await tester.ensureVisible(find.text('Instalar agora'));
    await tester.tap(find.text('Instalar agora'));
    await run(tester, 2);
    expect(updater.installed, ['0.1.3']);
    expect(find.textContaining('FA472'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await run(tester, 4);
  });

  testWidgets('sem a câmera, mostra o que fazer e volta sozinho quando ela abre', (tester) async {
    final device = FakeDevice()
      ..saved = doorState
      ..error = PlatformException(code: 'permission');
    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => FakeDetector(), openPose: () async => FakePose()));
    await run(tester, 3);
    expect(find.textContaining('FA469'), findsOneWidget);
    device.error = null;
    await run(tester, 40);
    expect(find.textContaining('FA469'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await run(tester, 4);
  });

  testWidgets('primeira vez: escolhe o balcão, muda o tempo, e cada função guarda os próprios números', (tester) async {
    final device = FakeDevice();
    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => FakeDetector(), openPose: () async => FakePose()));
    await run(tester, 3);
    expect(find.text('Onde este celular vai ficar?'), findsOneWidget);
    await tester.tap(find.text('Balcão'));
    await run(tester, 3);
    expect(number(tester, 'walkedOut'), '0');

    await tester.ensureVisible(find.text('Ajustar as áreas e os tempos'));
    await tester.tap(find.text('Ajustar as áreas e os tempos'));
    await run(tester, 2);
    await tester.ensureVisible(find.byTooltip('Aumentar').first);
    await tester.tap(find.byTooltip('Aumentar').first);
    await run(tester, 2);
    expect(find.text('11 s'), findsOneWidget);
    await tester.ensureVisible(find.text('Este celular não fica mais aqui (Balcão)'));
    await tester.tap(find.text('Este celular não fica mais aqui (Balcão)'));
    await run(tester, 2);
    await tester.tap(find.text('Porta'));
    await run(tester, 3);
    expect(number(tester, 'entered'), '0');
    final saved = jsonDecode(device.saved!) as Map<String, dynamic>;
    expect(saved['station'], 'door');
    expect((saved['desk'] as Map)['rules'], {'arrive': 11, 'attend': 5});
    await tester.pumpWidget(const SizedBox());
    await run(tester, 4);
  });

  testWidgets('calibrador: grava a pose, reconhece, guarda só as posições e avisa quando não vê os braços', (tester) async {
    tester.view.physicalSize = const Size(1200, 3000);
    addTearDown(tester.view.reset);
    FakePose.crossed = true;
    final device = FakeDevice();
    // A gravação anda pelo relógio de verdade do app: a imagem chega a cada passo.
    Future<void> seconds(int value) async {
      await tester.runAsync(() => Future<void>.delayed(Duration(seconds: value)));
      await run(tester, 8);
    }

    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => StillDetector(), openPose: () async => FakePose()));
    await run(tester, 3);
    await tester.tap(find.text('Calibrar poses'));
    await run(tester, 3);
    expect(find.textContaining('Punhos ✓'), findsOneWidget);
    await tester.tap(find.text('Gravar uma pose'));
    await run(tester, 3);
    await tester.enterText(find.byType(TextField), 'Braço cruzado');
    await tester.tap(find.text('Gravar'));
    await run(tester, 3);
    await seconds(5);
    await seconds(2);
    expect(find.text('► Braço cruzado'), findsOneWidget);
    expect(find.text('100% parecida'), findsOneWidget);
    final saved = (jsonDecode(device.saved!) as Map<String, dynamic>)['pose'] as Map<String, dynamic>;
    expect(saved.keys, unorderedEquals(['front', 'poses', 'since']));
    expect(((saved['poses'] as List).single as Map).keys, unorderedEquals(['name', 'arms']));

    // Outra posição: não é a pose gravada.
    FakePose.crossed = false;
    await run(tester, 4);
    expect(find.text('Braço cruzado'), findsOneWidget);

    // Sem ver os braços, a gravação não vale e a pose antiga continua.
    FakePose.hidden = true;
    await tester.tap(find.byTooltip('Gravar Braço cruzado de novo'));
    await run(tester, 3);
    await seconds(5);
    await seconds(2);
    FakePose.hidden = false;
    expect(find.textContaining('FA473'), findsOneWidget);
    expect(find.text('Braço cruzado'), findsOneWidget);

    await tester.tap(find.text('Usar a câmera da frente'));
    await run(tester, 3);
    expect(device.front, true);
    await tester.tap(find.text('Voltar'));
    await run(tester, 3);
    expect(device.front, false);
    expect(find.text('Onde este celular vai ficar?'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await run(tester, 4);
  });

  testWidgets('tela apagada: continua contando, guarda, e o toque traz os números; erro acende sozinho', (tester) async {
    final device = FakeDevice()..saved = doorState;
    final detector = FakeDetector()..y = -2000;
    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => detector, openPose: () async => FakePose()));
    await run(tester, 3);
    await tester.ensureVisible(find.text('Apagar a tela (continua contando)'));
    await tester.tap(find.text('Apagar a tela (continua contando)'));
    await run(tester, 2);
    expect(device.dimmed, true);
    expect(find.byType(CustomPaint), findsNothing);
    detector.y = 40;
    await run(tester, 60);
    expect(device.saved, contains('"entered":1'));
    await tester.tap(find.text('Contando. Toque para ver.'));
    await run(tester, 6);
    expect(device.dimmed, false);
    expect(number(tester, 'entered'), '1');

    await tester.ensureVisible(find.text('Apagar a tela (continua contando)'));
    await tester.tap(find.text('Apagar a tela (continua contando)'));
    await run(tester, 2);
    device.error = PlatformException(code: 'camera');
    await run(tester, 8);
    expect(device.dimmed, false);
    expect(find.textContaining('FA469'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await run(tester, 30);
  });
}
