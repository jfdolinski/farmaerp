import 'package:flutter/material.dart';

import 'cart.dart';
import 'discount_engine.dart';

/// Desconto por quantidade do produto ("Leve X, pague Y" ou progressivo): o texto da faixa do caixa,
/// com o que falta para ganhar ou se já foi aplicado. Vazio: o produto não tem nenhum valendo agora.
///
/// Conta a quantidade como o motor de descontos, por item da venda. Com mais de um desconto, mostra o
/// que já vale e o próximo a alcançar.
String? quantityOfferText(List<Map<String, dynamic>> rules, CartLine line, DiscountContext context) {
  // Item com PBM e taxa de entrega não têm desconto automático.
  if (line.pbm != null || line.deliveryFee) return null;
  final subject = line.product.discountSubject.isEmpty ? {'id': line.product.id} : line.product.discountSubject;
  // Vendido por peso: desconto por quantidade não vale.
  if (subject['sold_by_weight'] == true) return null;
  final units = line.quantityMilli ~/ 1000;
  final applied = {for (final item in line.autoApplied) item.ruleId};

  ({String title, int missing})? reached;
  ({String title, int missing})? next;
  var valid = false;
  for (final rule in rules) {
    final from = switch (rule['kind']) {
      'buy_x_pay_y' => rule['buy_quantity'],
      'quantity' => rule['min_quantity'],
      _ => null,
    };
    if (from is! num || !discountInForce(rule, context) || !discountTargets(rule, subject)) continue;
    final missing = from.toInt() - units;
    final offer = (title: _title(rule), missing: missing);
    if (missing > 0) {
      if (next == null || missing < next.missing) next = offer;
    } else {
      final counts = applied.contains('${rule['id']}');
      // Entre os já alcançados, o que está valendo; senão, qualquer um deles.
      if (reached == null || (counts && !valid)) reached = offer;
      valid = valid || counts;
    }
  }
  final parts = [
    if (reached != null) '${reached.title}: ${valid ? 'DESCONTO APLICADO' : 'VALE OUTRO DESCONTO MAIOR'}',
    if (next != null) '${next.title}: ${next.missing == 1 ? 'FALTA 1 UNIDADE' : 'FALTAM ${next.missing} UNIDADES'}',
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

String _title(Map<String, dynamic> rule) {
  if (rule['kind'] == 'buy_x_pay_y') {
    return 'LEVE ${(rule['buy_quantity'] as num).toInt()}, PAGUE ${(rule['pay_quantity'] as num).toInt()}';
  }
  final percent = num.tryParse('${rule['percent']}') ?? 0;
  final text = percent.toStringAsFixed(4).replaceFirst(RegExp(r'\.?0+$'), '').replaceFirst('.', ',');
  return '$text% A PARTIR DA ${(rule['min_quantity'] as num).toInt()}ª UNIDADE';
}

/// Faixa do desconto por quantidade: letras brancas em fundo preto, numa linha só, com a letra no maior
/// tamanho que cabe na largura (e no máximo [maxHeight] de altura, para não empurrar os itens).
class QuantityOfferStrip extends StatelessWidget {
  const QuantityOfferStrip({super.key, required this.text});

  final String text;

  static const maxHeight = 84.0;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      constraints: const BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(8),
        // No tema escuro, o fundo da tela também é escuro: o contorno separa a faixa.
        border: Border.all(color: Colors.white54),
      ),
      child: FittedBox(
        child: Text(
          text,
          key: const Key('quantity-offer-text'),
          maxLines: 1,
          softWrap: false,
          style: const TextStyle(color: Colors.white, fontSize: 32, height: 1.2, fontWeight: FontWeight.w800),
        ),
      ),
    ),
  );
}
