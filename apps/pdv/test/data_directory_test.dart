import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// No Windows, a pasta de dados do PDV (%APPDATA%\<CompanyName>\<ProductName>: banco local, chave do
// banco, logs e estado das atualizações) vem do recurso de versão do executável. Se esses nomes
// mudarem (como na troca da marca para Suri, versão 0.2.86), a atualização abre uma pasta vazia e o
// caixa vira outro terminal. A marca vai em FileDescription, na janela e no instalador.
void main() {
  test('o recurso do executável mantém a pasta de dados de sempre', () {
    final rc = File('windows/runner/Runner.rc').readAsStringSync();
    String value(String name) => RegExp('VALUE "$name", "([^"]*)"').firstMatch(rc)!.group(1)!;
    expect(value('CompanyName'), 'br.com.farmaerp');
    expect(value('ProductName'), 'farmaerp_pdv');
  });
}
