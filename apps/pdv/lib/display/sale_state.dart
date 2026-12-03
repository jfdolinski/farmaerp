import 'package:customer_display/customer_display.dart';

import '../pos/pos_controller.dart';

/// Monta o que a tela do cliente mostra, campo por campo: nunca o carrinho ou o cliente inteiros.
/// Medicamento controlado sai sem o nome já daqui, para ele nem passar pela rede.
DisplayState displayStateOf(PosController controller, {CompletedSale? done}) {
  final company = controller.database.fiscal?['company'];
  final store = company is Map ? '${company['trade_name'] ?? company['legal_name'] ?? ''}' : '';
  final cart = controller.cart;
  final open = controller.quoteMode || (controller.operator != null && controller.session != null);
  if (!open || cart.isEmpty) {
    if (done == null) return DisplayState(store: store);
    return DisplayState(phase: DisplayPhase.done, store: store, totalCents: done.totalCents, changeCents: done.changeCents);
  }
  return DisplayState(
    phase: controller.paying ? DisplayPhase.paying : DisplayPhase.sale,
    store: store,
    items: [
      for (final line in cart.lines)
        DisplayItem(
          name: line.product.controlledClass == null ? line.product.name : 'Medicamento',
          quantityMilli: line.quantityMilli,
          unitCents: line.unitPriceCents,
          discountCents: line.discountCents,
          totalCents: line.totalCents,
        ),
    ],
    subtotalCents: cart.subtotalCents,
    discountCents: cart.discountCents,
    totalCents: cart.totalCents,
    payments: [for (final payment in cart.payments) (label: payment.label, cents: payment.amountCents)],
    remainingCents: cart.remainingCents,
    changeCents: cart.changeCents,
  );
}
