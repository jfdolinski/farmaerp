import 'dart:convert';

import 'package:door_counter_app/log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime.utc(2027, 1, 4, 13, 7);
  late CounterLog log;
  setUp(() => log = CounterLog()..link('chave', name: 'BALCÃO', branch: 'CENTRO'));

  test('uuid versão 7, com a hora na frente', () {
    final id = uuidV7(DateTime.fromMillisecondsSinceEpoch(0x0123456789ab));
    expect(id, matches(r'^01234567-89ab-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'));
    expect(uuidV7(now), isNot(uuidV7(now)));
  });

  test('sem ligação nada é juntado; ligar de novo começa do zero', () {
    log.add([CounterEvent('unknown', now)]);
    log.link('outra', name: 'X', branch: 'Y');
    expect(log.waiting, 0);
    log.unlink();
    log
      ..add([CounterEvent('unknown', now)])
      ..counted('desk', now, const Duration(seconds: 5));
    expect([log.batch().events, log.batch().slots], [isEmpty, isEmpty]);
  });

  test('tempo, menor carga e maior temperatura de cada 10 minutos', () {
    log
      ..counted('desk', now, const Duration(milliseconds: 1600))
      ..counted('desk', now.add(const Duration(minutes: 2)), const Duration(milliseconds: 600))
      ..health('desk', now, const Health(battery: 80, temperature: 41))
      ..health('desk', now, const Health(battery: 78, temperature: 39.5))
      ..health('desk', now, const Health())
      ..counted('desk', now.add(const Duration(minutes: 3)), const Duration(seconds: 4));
    expect(log.batch().slots, [
      {'station': 'desk', 'at': '2027-01-04T13:00:00.000Z', 'seconds': 2, 'battery': 78, 'temperature': 41.0},
      {'station': 'desk', 'at': '2027-01-04T13:10:00.000Z', 'seconds': 4},
    ]);
  });

  test('confirmado sai da fila; o período de agora continua somando, e o que entrou no meio do envio fica', () {
    log
      ..counted('desk', now.subtract(const Duration(minutes: 10)), const Duration(seconds: 9))
      ..counted('desk', now, const Duration(seconds: 9))
      ..add([CounterEvent('attended', now, waited: const Duration(seconds: 3))]);
    final batch = log.batch();
    log
      ..add([CounterEvent('walked_out', now, waited: const Duration(seconds: 8), staff: 'free')])
      ..sent(batch, now);
    expect(log.batch().events.map((event) => event.kind), ['walked_out']);
    expect(log.batch().slots.map((slot) => slot['at']), ['2027-01-04T13:00:00.000Z']);
  });

  test('guarda e volta igual, com a mesma identidade de cada registro', () {
    log
      ..add([CounterEvent('walked_out', now, waited: const Duration(seconds: 8), staff: 'free'), CounterEvent('entered', now)])
      ..counted('door', now, const Duration(seconds: 9))
      ..health('door', now, const Health(battery: 50, temperature: 30.5));
    final text = jsonEncode(log.toJson());
    final back = CounterLog()..restore(jsonDecode(text) as Map<String, dynamic>);
    expect(jsonEncode(back.toJson()), text);
    expect(back.linked, true);
  });

  test('muito tempo sem internet: manda de 200 em 200 e a fila tem limite', () {
    log.add([for (var i = 0; i < 10050; i++) CounterEvent('entered', now)]);
    expect(log.waiting, 10000);
    expect(log.batch().events, hasLength(200));
  });
}
