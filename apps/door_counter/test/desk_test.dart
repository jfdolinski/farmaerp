import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:door_counter_app/counting.dart';
import 'package:door_counter_app/desk.dart';
import 'package:flutter_test/flutter_test.dart';

final frame = Frame(416, 312, Uint8List(416 * 312 * 4));
final opening = DateTime(2027, 1, 4, 8);

/// Pessoa com o meio do corpo neste ponto. Clientes ficam perto de y = 90; atendentes, de y = 230.
PersonBox at(double x, double y) => PersonBox(x - 25, y - 60, x + 25, y + 60, 0.9);

void main() {
  late DeskMonitor desk;
  late int time;
  setUp(() {
    desk = DeskMonitor();
    time = 0;
  });

  /// Passa [seconds] com estas pessoas, a 5 quadros por segundo.
  void wait(num seconds, List<PersonBox> people) {
    for (var i = 0; i < seconds * 5; i++) {
      time += 200;
      desk.update(people, frame, Duration(milliseconds: time), opening.add(Duration(milliseconds: time)));
    }
  }

  /// Anda em linha reta, sem mais ninguém mudar de lugar.
  void walk(Point<double> from, Point<double> to, [List<PersonBox> others = const []]) {
    for (var i = 0; i <= 10; i++) {
      wait(0.2, [at(from.x + (to.x - from.x) * i / 10, from.y + (to.y - from.y) * i / 10), ...others]);
    }
  }

  List<int> numbers() => [desk.totals.arrived, desk.totals.attended, desk.totals.walkedOut, desk.totals.unknown];

  test('esperou e foi atendido: conta a espera até o atendente chegar', () {
    wait(20, [at(200, 90)]);
    expect(numbers(), [1, 0, 0, 0]);
    expect([desk.waiting, desk.staffNow], [1, 0]);
    wait(6, [at(200, 90), at(200, 230)]);
    expect(numbers(), [1, 1, 0, 0]);
    expect([desk.waiting, desk.staffNow], [0, 1]);
    expect(desk.totals.average.inSeconds, closeTo(20, 1));
    // Foi embora depois de atendido: não é perda.
    walk(const Point(200, 90), const Point(-20, 90));
    wait(20, []);
    expect(numbers(), [1, 1, 0, 0]);
  });

  test('foi embora sem atendimento, com o motivo do balcão', () {
    // Ninguém do outro lado.
    wait(30, [at(200, 90)]);
    walk(const Point(200, 90), const Point(10, 90));
    wait(5, []);
    expect(numbers(), [1, 0, 1, 0]);
    expect(desk.totals.walkOuts.first.staff, StaffThen.none);
    expect(desk.totals.walkOuts.first.waited.inSeconds, closeTo(31, 2));
    expect(desk.totals.walkOuts.first.at.difference(opening).inSeconds, closeTo(32, 2));

    // Havia um atendente longe, sem atender ninguém.
    final away = at(390, 230);
    wait(30, [at(80, 90), away]);
    walk(const Point(80, 90), const Point(5, 90), [away]);
    wait(5, [away]);
    expect(numbers(), [2, 0, 2, 0]);
    expect(desk.totals.walkOuts.first.staff, StaffThen.free);

    // O único atendente estava com outro cliente.
    final other = [at(330, 90), at(330, 230)];
    wait(30, [at(80, 90), ...other]);
    walk(const Point(80, 90), const Point(5, 90), other);
    wait(5, other);
    expect(desk.totals.walkOuts.first.staff, StaffThen.busy);
    expect(numbers(), [4, 1, 3, 0]);
  });

  test('quem só passa na frente do balcão não conta; atendente que só passa não atende', () {
    walk(const Point(10, 90), const Point(400, 90));
    wait(20, []);
    expect(numbers(), [0, 0, 0, 0]);
    wait(15, [at(200, 90)]);
    wait(2, [at(200, 90), at(200, 230)]);
    wait(5, [at(200, 90)]);
    wait(4, [at(200, 90), at(200, 230)]);
    wait(1, [at(200, 90)]);
    expect(numbers(), [1, 0, 0, 0]);
  });

  test('tapado por alguém e de volta no mesmo lugar é a mesma espera; sumiu de vez no meio da área: não sei', () {
    wait(15, [at(200, 90)]);
    wait(8, []);
    wait(15, [at(205, 92)]);
    expect(numbers(), [1, 0, 0, 0]);
    wait(6, [at(205, 92), at(200, 230)]);
    expect(desk.totals.longest.inSeconds, closeTo(38, 1));
    desk.reset();
    wait(15, [at(200, 90)]);
    wait(25, []);
    expect(numbers(), [2, 1, 0, 1]);
  });

  test('um passo para fora da área e de volta não é ir embora', () {
    wait(15, [at(200, 90)]);
    walk(const Point(200, 90), const Point(200, 155));
    walk(const Point(200, 155), const Point(200, 90));
    wait(5, [at(200, 90)]);
    expect(numbers(), [1, 0, 0, 0]);
  });

  test('os tempos mudam a regra', () {
    desk.rules = const DeskRules(arriveSeconds: 30, attendSeconds: 2);
    wait(20, [at(200, 90)]);
    expect(numbers(), [0, 0, 0, 0]);
    wait(3, [at(200, 90), at(200, 230)]);
    expect(numbers(), [1, 1, 0, 0]);
  });

  test('áreas, tempos e números guardados voltam iguais', () {
    wait(30, [at(200, 90)]);
    walk(const Point(200, 90), const Point(10, 90));
    wait(5, []);
    final json = jsonEncode(desk.totals.toJson());
    expect(jsonEncode(DeskTotals.fromJson(jsonDecode(json) as Map<String, dynamic>).toJson()), json);
    final zone = desk.staff.moved(2, const Point(0.8, 0.9));
    expect(Zone.fromJson(jsonDecode(jsonEncode(zone.toJson())) as List).corners, zone.corners);
    final rules = DeskRules.fromJson(const DeskRules(arriveSeconds: 7, attendSeconds: 3).toJson());
    expect([rules.arriveSeconds, rules.attendSeconds], [7, 3]);
  });

  test('um registro por atendimento para o Suri web, com a hora da chegada; ajustar no meio vira "não sei"', () {
    wait(20, [at(200, 90)]);
    expect(desk.events, isEmpty);
    wait(6, [at(200, 90), at(200, 230)]);
    final attended = desk.events.single;
    expect([attended.kind, attended.staff], ['attended', null]);
    expect(attended.waited!.inSeconds, closeTo(20, 1));
    expect(attended.at.difference(opening).inSeconds, closeTo(0, 1));
    walk(const Point(200, 90), const Point(-20, 90));
    wait(20, []);
    desk.events.clear();

    wait(20, [at(200, 90)]);
    walk(const Point(200, 90), const Point(-20, 90));
    wait(5, []);
    final gone = desk.events.single;
    expect([gone.kind, gone.staff], ['walked_out', 'none']);
    desk.events.clear();

    wait(20, [at(300, 90)]);
    desk.reset();
    expect(desk.events.single.kind, 'unknown');
    expect(desk.totals.arrived, desk.totals.attended + desk.totals.walkedOut + desk.totals.unknown);
  });
}
