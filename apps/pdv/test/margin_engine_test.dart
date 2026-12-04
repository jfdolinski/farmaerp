import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:farmaerp_pdv/pos/margin.dart';

/// A conta da margem mínima precisa dar o mesmo resultado da central: os casos são os mesmos do
/// teste do banco (packages/margin-cases/cases.json).
void main() {
  final cases = jsonDecode(File('../../packages/margin-cases/cases.json').readAsStringSync()) as Map<String, dynamic>;
  int scaled(Object? value, int scale) => ((value! as num) * scale).round();

  for (final c in (cases['margin'] as List).cast<Map<String, dynamic>>()) {
    test(c['name'] as String, () {
      final result = saleMargin([
        for (final item in (c['items'] as List).cast<Map<String, dynamic>>())
          (
            totalCents: scaled(item['total'], 100),
            pbmDiscountCents: scaled(item['pbm_discount'], 100),
            quantityMilli: scaled(item['quantity'], 1000),
            costMicros: item['cost'] == null ? null : scaled(item['cost'], 1000000),
          ),
      ], c['min'] == null ? null : scaled(c['min'], 100));
      final expected = c['expected'] as Map<String, dynamic>;
      expect(result.revenueCents, scaled(expected['revenue'], 100));
      expect(result.costCents, scaled(expected['cost'], 100));
      expect(result.marginBp, expected['margin'] == null ? null : scaled(expected['margin'], 100));
      expect(result.below, expected['below']);
    });
  }
}
