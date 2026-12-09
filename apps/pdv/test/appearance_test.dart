import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/display_settings.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/ui/caps.dart' as caps_ui;
import 'package:farmaerp_pdv/ui/pdv_report.dart';
import 'package:farmaerp_pdv/ui/pdv_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'caps_finders.dart';
import 'pos_test.dart' show FakePrinter, hashFor, operatorId, user;

const branchId = '019a0000-0000-7000-8000-000000000005';

LocalDatabase withProfile(String profile, {String? pin}) {
  final database = LocalDatabase.inMemory();
  database.applyPage(
    PullPage(format: 3, until: '1', items: [
      PullItem(type: 'fiscal', id: branchId, data: {
        'branch': {'id': branchId, 'name': 'Loja Centro', 'cnpj': '11222333000181'},
        'company': {'trade_name': 'Farmácia Demonstração'},
        'series': const [],
        'terminal_profile': profile,
      }),
      if (pin != null) user(operatorId, 3, 'Operador Centro', pin: pin),
    ]),
    now: DateTime(2026, 11, 24, 10),
  );
  return database;
}

void main() {
  group('aparência', () {
    test('uma cor base, o mesmo tom em todos os terminais (orçamento, caixa e autoatendimento)', () {
      final blue = TerminalKind.values.map((kind) => DisplaySettings.toneOf('blue', kind)).toList();
      expect(blue, [Colors.blue[600], Colors.blue[600], Colors.blue[600]]);
      expect(DisplaySettings.toneOf('green', TerminalKind.selfService), Colors.green[600]);
      // Cor desconhecida cai no azul; texto legível sobre cada tom.
      expect(DisplaySettings.toneOf('rosa', TerminalKind.cashier), Colors.blue[600]);
      expect(DisplaySettings.onTone(Colors.blue[900]!), Colors.white);
      expect(DisplaySettings.onTone(Colors.orange[300]!), Colors.black87);
      expect(TerminalKind.of('self_service'), TerminalKind.selfService);
      expect(TerminalKind.of('outro'), TerminalKind.cashier);
    });

    test('cor e negrito ficam guardados no terminal; a barra do orçamento tem a cor da aplicação', () {
      final database = withProfile('quote');
      final settings = DisplaySettings(database);
      expect([settings.color, settings.bold], ['blue', false]);
      expect(settings.theme().appBarTheme.backgroundColor, Colors.blue[600]);
      expect(settings.theme().textTheme.bodyMedium?.fontWeight, isNot(FontWeight.bold));
      settings.update(color: 'purple', bold: true);
      settings.update(color: 'rosa');
      final again = DisplaySettings(database);
      expect([again.color, again.bold], ['purple', true]);
      expect(again.theme().appBarTheme.backgroundColor, Colors.deepPurple[600]);
      expect(again.theme(TerminalKind.selfService).appBarTheme.backgroundColor, Colors.deepPurple[600]);
      expect(again.theme().textTheme.bodyMedium?.fontWeight, FontWeight.bold);
      expect(again.theme().textTheme.titleLarge?.fontWeight, FontWeight.bold);
      again.update(bold: false);
      expect(DisplaySettings(database).bold, isFalse);
      database.close();
    });

    test('cor livre em hexadecimal: guardada em maiúsculas com #, vale como tom; inválida é ignorada', () {
      expect(DisplaySettings.normalizeColor('1e88e5'), '#1E88E5');
      expect(DisplaySettings.normalizeColor(' #a1b2c3 '), '#A1B2C3');
      expect(DisplaySettings.normalizeColor('green'), 'green');
      for (final bad in ['#12345', '#GGGGGG', 'rosa', '', null]) {
        expect(DisplaySettings.normalizeColor(bad), isNull, reason: '$bad');
      }
      expect(DisplaySettings.toneOf('#1E88E5', TerminalKind.quote), const Color(0xFF1E88E5));
      expect(DisplaySettings.hexOf(const Color(0xFF00897B)), '#00897B');
      final database = withProfile('cashier');
      final settings = DisplaySettings(database);
      settings.update(color: 'a1b2c3');
      settings.update(color: '#XYZ');
      expect(DisplaySettings(database).color, '#A1B2C3');
      expect(DisplaySettings(database).theme().appBarTheme.backgroundColor, const Color(0xFFA1B2C3));
      database.setSetting(DisplaySettings.colorKey, 'lixo');
      expect(DisplaySettings.colorOf(database), 'blue');
      database.close();
    });

    testWidgets('seletor: atalho das cores prontas, hexadecimal digitado e matiz', (tester) async {
      final database = withProfile('cashier');
      final settings = DisplaySettings(database);
      await tester.binding.setSurfaceSize(const Size(900, 900));
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: ListenableBuilder(
          listenable: settings,
          builder: (context, _) => BaseColorPicker(settings: settings),
        ))),
      ));
      await tester.tap(find.byKey(const Key('base-color-green')));
      await tester.pump();
      expect(settings.color, 'green');
      expect(tester.widget<caps_ui.TextField>(find.byKey(const Key('base-color-hex'))).controller!.text, DisplaySettings.hexOf(Colors.green[600]!));
      // Código incompleto não muda nada; completo aplica na hora.
      await tester.enterText(find.byKey(const Key('base-color-hex')), '#12');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(settings.color, 'green');
      expect(findTextContaining('6 dígitos'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('base-color-hex')), '#7b1fa2');
      await tester.pump();
      expect(settings.color, '#7B1FA2');
      // O matiz leva para qualquer cor, guardada em hexadecimal.
      await tester.drag(find.byKey(const Key('base-color-hue')), const Offset(-200, 0));
      await tester.pump();
      expect(settings.color, isNot('#7B1FA2'));
      expect(settings.color, startsWith('#'));
      await tester.binding.setSurfaceSize(null);
      database.close();
    });

    testWidgets('cartão de resumo: nome e valor centralizados, com sombra', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Center(child: PdvFigure(label: 'Total', value: '10,00')))));
      final column = tester.widget<Column>(find.descendant(of: find.byType(PdvFigure), matching: find.byType(Column)));
      expect(column.crossAxisAlignment, CrossAxisAlignment.center);
      final box = tester.widget<Container>(find.descendant(of: find.byType(PdvFigure), matching: find.byType(Container)).first);
      expect((box.decoration! as BoxDecoration).boxShadow, PdvShape.shadow);
    });

    for (final (profile, title) in [('quote', 'Orçamento 4'), ('cashier', 'Caixa 4'), ('self_service', 'Autoatendimento 4')]) {
      testWidgets('tela do terminal $profile: nome, ícone, faixa e tom próprios', (tester) async {
        final pin = profile == 'quote' ? null : await tester.runAsync(() => hashFor('2468'));
        final database = withProfile(profile, pin: pin);
        database.setSetting(DisplaySettings.colorKey, 'green');
        final kind = TerminalKind.of(profile);
        final controller = PosController(
          database: database,
          auth: PosAuth(database: database),
          printer: FakePrinter.new,
          terminalNumber: () => 4,
        );
        await tester.binding.setSurfaceSize(const Size(1280, 900));
        await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
        if (pin != null) {
          // Tela de entrada: só a imagem e o login; a barra, a faixa e o status vêm depois de entrar.
          expect(find.byKey(const Key('login-card')), findsOneWidget);
          expect(find.byType(AppBar), findsNothing);
          expect(find.byKey(Key('terminal-band-$profile')), findsNothing);
          expect(find.byKey(const Key('pos-status-bar')), findsNothing);
          await tester.runAsync(() => controller.login('3', '2468'));
          controller.openShift(0);
          await tester.pump();
        }
        expect(tester.widget<Text>(find.byKey(const Key('terminal-title'))).data, caps_ui.caps(pin == null ? title : '$title · Operador Centro'));
        expect(find.descendant(of: find.byKey(const Key('terminal-kind')), matching: find.byIcon(kind.icon)), findsOneWidget);
        expect(find.byKey(Key('terminal-band-$profile')), findsOneWidget);
        expect(find.descendant(of: find.byKey(Key('terminal-band-$profile')), matching: findText(kind.label)), findsOneWidget);
        // O tipo do terminal fica no cartão de finalização, não numa faixa embaixo da barra de cima.
        expect(find.descendant(of: find.byKey(const Key('sale-header')), matching: find.byKey(Key('terminal-band-$profile'))), findsOneWidget);
        expect(find.descendant(of: find.byType(AppBar), matching: find.byKey(Key('terminal-band-$profile'))), findsNothing);
        final bar = tester.widget<Material>(find.descendant(of: find.byType(AppBar), matching: find.byType(Material)).first);
        expect(bar.color, Colors.green[600]);
        expect(findTextContaining('· ${kind.label} 4'), findsOneWidget);
        await tester.binding.setSurfaceSize(null);
        database.close();
      });
    }
  });

  group('caixa alta', () {
    testWidgets('textos, rótulos e o que se digita aparecem em caixa alta; senha não muda', (tester) async {
      final typed = TextEditingController();
      final secret = TextEditingController();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              const caps_ui.Text('Venda concluída', key: Key('label')),
              caps_ui.TextField(
                key: const Key('typed'),
                controller: typed,
                decoration: const caps_ui.InputDecoration(labelText: 'Nome do cliente', errorText: 'Digite três letras'),
              ),
              caps_ui.TextField(key: const Key('secret'), controller: secret, obscureText: true),
            ],
          ),
        ),
      ));
      expect(find.text('VENDA CONCLUÍDA'), findsOneWidget);
      expect(find.text('NOME DO CLIENTE'), findsOneWidget);
      expect(find.text('DIGITE TRÊS LETRAS'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('typed')), 'joão da silva');
      expect(typed.text, 'JOÃO DA SILVA');
      await tester.enterText(find.byKey(const Key('secret')), 'abc123');
      expect(secret.text, 'abc123');
    });
  });
}
