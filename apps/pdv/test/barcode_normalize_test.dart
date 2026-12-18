import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('código de barras lido vira 13 dígitos, como a central grava', () {
    expect(normalizeBarcode('7891234567895'), '7891234567895');
    expect(normalizeBarcode(' 78912345 '), '0000078912345');
    expect(normalizeBarcode('17891234567892'), '7891234567892');
    expect(normalizeBarcode('123'), '0000000000123');
    // O que não é só número (código de lote, por exemplo) fica como veio.
    expect(normalizeBarcode('LOTE-12'), 'LOTE-12');
    expect(normalizeBarcode(''), '');
  });
}
