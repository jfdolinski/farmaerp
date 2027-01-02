import 'dart:convert';

import 'package:door_counter_app/app.dart';
import 'package:door_counter_app/counting.dart';
import 'package:door_counter_app/detector.dart';
import 'package:door_counter_app/device.dart';
import 'package:door_counter_app/station.dart';
import 'package:door_counter_app/updater.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeDevice implements Device {
  String? saved;
  PlatformException? error;

  @override
  Future<Frame> nextFrame() async {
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
    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => FakeDetector()));
    await run(tester, 40);
    expect([number(tester, 'entered'), number(tester, 'left')], ['1', '0']);

    await tester.pumpWidget(const SizedBox());
    await run(tester, 2);
    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => FakeDetector()..y = 400));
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
    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => FakeDetector()..y = -400));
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
    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => FakeDetector()));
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
    await tester.pumpWidget(CounterApp(device: device, openDetector: () async => FakeDetector()));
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
}
