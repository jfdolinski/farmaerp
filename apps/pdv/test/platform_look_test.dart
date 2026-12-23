import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/display_settings.dart';
import 'package:farmaerp_pdv/ui/fit_screen.dart';
import 'package:farmaerp_pdv/ui/pdv_scroll_behavior.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// O PDV tem o mesmo arranjo no Android e no Windows: os mesmos componentes, com as mesmas medidas.
void main() {
  Future<Map<String, Size>> measure(WidgetTester tester, TargetPlatform platform) async {
    debugDefaultTargetPlatformOverride = platform;
    try {
      await tester.pumpWidget(MaterialApp(
        key: ValueKey(platform),
        theme: DisplaySettings.themeFor(color: 'blue', kind: TerminalKind.cashier),
        scrollBehavior: const PdvScrollBehavior(),
        home: Scaffold(
          body: ListView(
            children: [
              Row(children: [
                FilledButton(onPressed: () {}, child: const Text('Finalizar')),
                OutlinedButton(onPressed: () {}, child: const Text('Cancelar')),
                TextButton(onPressed: () {}, child: const Text('Voltar')),
                IconButton(onPressed: () {}, icon: const Icon(Icons.add)),
                Checkbox(value: true, onChanged: (_) {}),
                Switch(value: true, onChanged: (_) {}),
                const Chip(label: Text('Pix')),
              ]),
              const TextField(decoration: InputDecoration(labelText: 'Produto')),
              const ListTile(title: Text('Dipirona'), subtitle: Text('Caixa')),
              CheckboxListTile(value: true, onChanged: (_) {}, title: const Text('Imprimir')),
            ],
          ),
        ),
      ));
      await tester.pumpAndSettle();
      return {
        for (final type in [FilledButton, OutlinedButton, TextButton, IconButton, Checkbox, Switch, Chip, TextField, ListTile])
          '$type': tester.getSize(find.byType(type).first),
        'barras': Size(find.byType(Scrollbar).evaluate().length.toDouble(), 0),
      };
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  testWidgets('botões, campos, listas e barra de rolagem medem o mesmo no Android e no Windows', (tester) async {
    final windows = await measure(tester, TargetPlatform.windows);
    expect(await measure(tester, TargetPlatform.android), windows);
    expect(windows['barras']!.width, greaterThan(0));
  });

  testWidgets('a letra grande do aparelho não vale no Android; no Windows, continua valendo', (tester) async {
    final database = LocalDatabase.inMemory();
    addTearDown(database.close);
    final settings = DisplaySettings(database)..update(scale: 1.1);
    Future<double> scale(TargetPlatform platform) async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        late double seen;
        await tester.pumpWidget(MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
          child: Builder(
            key: ValueKey(platform),
            builder: (context) => settings.apply(context, Builder(builder: (context) {
              seen = MediaQuery.textScalerOf(context).scale(1);
              return const SizedBox();
            })),
          ),
        ));
        return seen;
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }

    expect(await scale(TargetPlatform.android), closeTo(1.1, 0.001));
    expect(await scale(TargetPlatform.windows), closeTo(1.65, 0.001));
  });

  test('tablet pequeno reduz até 40% para manter o arranjo', () {
    expect(FitScreen.scaleFor(const Size(800, 480), least: FitScreen.androidMinScale), 0.5);
    expect(FitScreen.scaleFor(const Size(800, 480)), FitScreen.minScale);
    expect(FitScreen.scaleFor(const Size(400, 300), least: FitScreen.androidMinScale), 0.4);
  });
}
