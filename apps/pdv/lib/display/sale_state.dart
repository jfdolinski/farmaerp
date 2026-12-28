import 'package:customer_display/customer_display.dart';

import '../local/local_database.dart' show maskDocument;
import '../pos/pos_controller.dart';

/// Monta o que a tela do cliente mostra, campo por campo: nunca o carrinho ou o cliente inteiros.
/// Medicamento controlado sai sem o nome já daqui, para ele nem passar pela rede.
/// Situação do caixa: fechado sem turno; bloqueado sem operador ou esperando o vendedor.
CashierStatus cashierStatusOf(PosController controller) {
  if (!controller.quoteMode) {
    if (controller.session == null && controller.database.openCashSession == null) return CashierStatus.closed;
    if (controller.operator == null || controller.session == null) return CashierStatus.blocked;
  }
  return controller.sellerLock || controller.cart.seller == null ? CashierStatus.blocked : CashierStatus.open;
}

/// Só o primeiro nome, sem mais nada do cadastro.
String firstName(String name) => name.trim().split(RegExp(r'\s+')).first;

DisplayState displayStateOf(
  PosController controller, {
  CompletedSale? done,
  String customerRef = '',
  CustomerStep step = CustomerStep.none,
  bool canIdentify = false,
  String appUrl = '',
  bool canInvoiceDocument = false,
}) {
  final cashier = cashierStatusOf(controller);
  final person = cashier == CashierStatus.open ? controller.cart.customer : null;
  final name = person == null ? '' : firstName(person.name);
  final ref = person == null ? '' : customerRef;
  final company = controller.database.fiscal?['company'];
  final store = company is Map ? '${company['trade_name'] ?? company['legal_name'] ?? ''}' : '';
  final cart = controller.cart;
  final invoice = maskDocument(cart.invoiceDocument) ?? '';
  final pix = controller.paying ? controller.pixCharge : null;
  final open = controller.quoteMode || (controller.operator != null && controller.session != null);
  if (!open || cart.isEmpty) {
    if (done == null) {
      return DisplayState(store: store, cashier: cashier, customer: name, customerRef: ref, step: step, canIdentify: canIdentify, appUrl: appUrl, invoiceDocument: invoice, canInvoiceDocument: canInvoiceDocument, askInvoiceDocument: controller.asksInvoiceDocument);
    }
    return DisplayState(
      phase: DisplayPhase.done, store: store, cashier: cashier, totalCents: done.totalCents, changeCents: done.changeCents, appUrl: appUrl,
    );
  }
  return DisplayState(
    phase: controller.paying ? DisplayPhase.paying : DisplayPhase.sale,
    store: store,
    items: [
      for (final line in cart.lines)
        DisplayItem(
          name: line.product.controlledClass == null ? line.product.name : 'Medicamento',
          quantityMilli: line.quantityMilli,
          byWeight: line.product.soldByWeight,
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
    cashier: cashier,
    customer: name,
    customerRef: ref,
    step: step,
    canIdentify: canIdentify, appUrl: appUrl, invoiceDocument: invoice, canInvoiceDocument: canInvoiceDocument, askInvoiceDocument: controller.asksInvoiceDocument,
    // Pix por QR Code: só no pagamento. O texto é o mesmo que o caixa mostra (chave de quem recebe, nunca do cliente).
    pixCode: pix?.code ?? '',
    pixCents: pix?.cents ?? 0,
    pixReceiver: pix?.receiver ?? '',
  );
}
