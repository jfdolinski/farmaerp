import 'package:farmaerp_pdv/core/device_label.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('no computador vale o nome da máquina; no Android, "Android"', () {
    expect(deviceLabel(isAndroid: false, hostname: 'CAIXA-01'), 'CAIXA-01');
    expect(deviceLabel(isAndroid: true, hostname: 'localhost'), 'Android');
  });
}
