import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Menu da barra de cima onde fica cada opção (Atendimento, Caixa, Vendas, Sistema).
const _menuOf = {
  'menu-customer': 'menu-service',
  'menu-quote': 'menu-service',
  'menu-invoice-document': 'menu-service',
  'menu-delivery': 'menu-service',
  'menu-credit-receipt': 'menu-service',
  'menu-pbm': 'menu-service',
  'menu-checkout-quantity': 'menu-service',
  'version-info': 'menu-system',
  'cash-withdrawal': 'menu-cash',
  'cash-supply': 'menu-cash',
  'close-shift': 'menu-cash',
  'sales-open': 'menu-sales',
  'return-open': 'menu-sales',
  'deliveries-open': 'menu-sales',
  'separation-open': 'menu-sales',
  'purchase-request-open': 'menu-sales',
  'web-open': 'menu-system',
  'update-open': 'menu-system',
  'display-settings-open': 'menu-system',
  'customer-display-open': 'menu-system',
  'printer-settings': 'menu-system',
  'face-enroll-open': 'menu-system',
};

/// Abre o menu da barra de cima que tem a opção [item] (pela chave da opção).
Future<void> openMenuOf(WidgetTester tester, String item) async {
  await tester.tap(find.byKey(Key(_menuOf[item]!)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

/// Opção do menu já aberto, para conferir se está apagada.
MenuItemButton menuItem(WidgetTester tester, String item) => tester.widget<MenuItemButton>(find.byKey(Key(item)));
