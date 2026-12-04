import 'package:flutter_test/flutter_test.dart';
import 'package:staff_app/format.dart';

void main() {
  test('dinheiro, unidades e percentual em português', () {
    expect(money(1234.5), 'R\$ 1.234,50');
    expect(money(0), 'R\$ 0,00');
    expect(money(-12.345), '-R\$ 12,35');
    expect(money(1000000), 'R\$ 1.000.000,00');
    expect(units(12), '12');
    expect(units(12.5), '12,5');
    expect(units(1234.125), '1.234,125');
    expect(percent(87.456), '87,5%');
    expect(percent(100), '100%');
  });

  test('mês: datas para a central, nome e vizinhos', () {
    const december = Month(2026, 12);
    expect([december.key, december.firstDay, december.lastDay, december.label], ['2026-12', '2026-12-01', '2026-12-31', 'dezembro de 2026']);
    expect(december.next, const Month(2027, 1));
    expect(const Month(2027, 1).previous, december);
    expect(const Month(2028, 2).lastDay, '2028-02-29');
    // 1h da manhã em UTC do dia 1º ainda é o mês anterior em Brasília.
    expect(Month.current(DateTime.utc(2027, 1, 1, 1)), december);
    expect(Month.current(DateTime.utc(2027, 1, 1, 3)), const Month(2027, 1));
  });

  test('data e hora em Brasília; versão maior', () {
    expect(dayTime('2026-12-04T13:05:00Z'), '04/12 10:05');
    expect(dayTime('nada'), '');
    expect(isNewerVersion('1.2.0', '1.1.9'), isTrue);
    expect(isNewerVersion('1.2.0', '1.2.0'), isFalse);
    expect(isNewerVersion('0.0.0', '0.1.0'), isFalse);
    expect(isNewerVersion('abc', '0.1.0'), isFalse);
  });
}
