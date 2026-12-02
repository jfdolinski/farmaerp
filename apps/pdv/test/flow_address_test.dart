import 'package:farmaerp_pdv/pos/flow_address.dart';
import 'package:flutter_test/flutter_test.dart';

// Endereço que vai para o Flow (entrega e taxa): no formato que o mapa acha, com o complemento na
// referência.
void main() {
  test('linha completa, só com vírgulas, sem "/", " - " nem "CEP"', () {
    expect(
      flowAddressLine(street: 'Avenida Fredolin Wolf', number: '1234', district: 'Pilarzinho', city: 'Curitiba', state: 'pr', postalCode: '82115000'),
      'Avenida Fredolin Wolf, 1234, Pilarzinho, Curitiba, PR, 82115-000',
    );
  });

  test('partes vazias saem sem vírgula sobrando; sem número vai S/N', () {
    expect(flowAddressLine(street: 'Rua A', number: ' ', city: 'Curitiba', state: 'PR'), 'Rua A, S/N, Curitiba, PR');
    expect(flowAddressLine(street: 'Rua A', number: '10', district: '', city: 'Curitiba', state: 'PR', postalCode: '8211'), 'Rua A, 10, Curitiba, PR');
    expect(flowAddressLine(street: '  Rua   A  ', number: 'S/N', city: 'Curitiba', state: 'PR', postalCode: '82115-000'), 'Rua A, S/N, Curitiba, PR, 82115-000');
    expect(flowAddressOf({'street': 'Rua B', 'street_number': null, 'district': 'Centro', 'city': 'Curitiba', 'state': 'PR', 'postal_code': '80000000'}),
        'Rua B, S/N, Centro, Curitiba, PR, 80000-000');
    expect(missingNumber(' '), isTrue);
    expect(missingNumber('S/N'), isFalse);
  });

  test('complemento na frente da referência; passou do tamanho, corta a referência', () {
    expect(flowReference('Apto 12', 'perto do mercado'), 'Apto 12. Ref.: perto do mercado');
    expect(flowReference('Apto 12', null), 'Apto 12');
    expect(flowReference(' ', 'perto do mercado'), 'perto do mercado');
    expect(flowReference(null, null), isNull);
    final long = flowReference('Fundos', 'x' * 300)!;
    expect(long.length, flowReferenceMax);
    expect(long, startsWith('Fundos. Ref.: xxx'));
    expect(flowReference('c' * 250, 'perto')!, 'c' * flowReferenceMax);
  });
}
