import 'package:flutter/material.dart' hide Text;

import '../ui/caps.dart';
import '../ui/pdv_theme.dart';
import 'cart.dart';
import 'money.dart';

/// Linhas acima do total quando a venda tem desconto: a soma dos itens sem os descontos (Subtotal)
/// e, logo abaixo, quanto o cliente economizou, em destaque. Sem desconto, nada aparece.
class CartSavings extends StatelessWidget {
  const CartSavings({super.key, required this.cart});

  final Cart cart;

  @override
  Widget build(BuildContext context) {
    if (cart.discountCents <= 0) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Subtotal: ${formatCents(cart.subtotalCents)}', key: const Key('cart-subtotal')),
        Container(
          key: const Key('cart-savings'),
          margin: const EdgeInsets.only(top: 4),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: PdvColors.ok.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(PdvShape.field),
          ),
          child: Row(
            children: [
              const Icon(Icons.savings_outlined, size: 18, color: PdvColors.ok),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Você economizou: ${formatCents(cart.discountCents)}',
                  style: const TextStyle(color: PdvColors.ok, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
