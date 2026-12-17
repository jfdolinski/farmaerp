import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/pos/cart.dart';
import 'package:farmaerp_pdv/pos/pos_auth.dart';
import 'package:farmaerp_pdv/pos/pos_controller.dart';
import 'package:farmaerp_pdv/pos/pos_screen.dart';
import 'package:farmaerp_pdv/ui/glow_border.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'check_coupon_test.dart' as coupon;
import 'discounts_test.dart' as discounts;
import 'pos_test.dart' show FakePrinter, hashFor;

// Pedido de 17/12: a tela de venda abre pedindo o vendedor (como depois de concluir uma venda), o
// painel mostra o Subtotal e o "Você economizou" só com desconto, e os botões Pagamento e Lançar
// pagamento têm o brilho discreto girando na borda.

void main() {
  setUpAll(() async {
    final pin = await hashFor('2468');
    coupon.pin = pin;
    discounts.pin = pin;
  });

  PosController build(LocalDatabase database, DateTime now) => PosController(
    database: database,
    auth: PosAuth(database: database, clock: () => now),
    printer: FakePrinter.new,
    terminalNumber: () => 1,
    clock: () => now,
  );

  group('tela de venda abrindo pede o vendedor', () {
    final now = coupon.synced.add(const Duration(minutes: 5));

    Future<PosController> open({String? fixedSeller}) async {
      final database = coupon.seeded(fixedSeller: fixedSeller);
      addTearDown(database.close);
      final controller = build(database, now);
      await controller.login('3', '2468');
      controller.openShift(0);
      return controller;
    }

    test('sem vendedor padrão, bloqueia ao abrir; com ele, o padrão entra e não bloqueia', () async {
      final free = await open();
      free.lockForSellerOnOpen();
      expect(free.sellerLock, isTrue);
      expect(free.sellerLockAfterSale, isFalse);
      expect(await free.identifySeller('42'), isTrue);
      expect(free.sellerLock, isFalse);

      final fixed = await open(fixedSeller: coupon.clerkId);
      fixed.lockForSellerOnOpen();
      expect(fixed.sellerLock, isFalse);
      expect(fixed.cart.seller?.id, coupon.clerkId);
    });

    test('venda guardada com vendedor não bloqueia ao abrir de novo', () async {
      final controller = await open();
      expect(await controller.identifySeller('42'), isTrue);
      controller.scan('7890000000017');
      controller.logout();
      await controller.login('3', '2468');
      controller.lockForSellerOnOpen();
      expect(controller.sellerLock, isFalse);
      expect(controller.cart.lines, hasLength(1));
    });

    testWidgets('a tela preta já aparece ao abrir, sem o troco da venda anterior; o vendedor libera', (tester) async {
      late PosController controller;
      await tester.runAsync(() async {
        controller = await open();
        // Uma venda com troco antes: depois dela, a tela preta mostra o troco.
        await controller.identifySeller('42');
        controller.scan('7890000000017');
        controller.startPayment();
        controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: 2000));
        await controller.finish();
      });
      expect(controller.sellerLock, isTrue);
      expect(controller.sellerLockAfterSale, isTrue);
      expect(controller.lastSale?.changeCents, 1000);
      // Sai e entra de novo: a tela de venda abre pedindo o vendedor, sem o troco antigo.
      controller.logout();
      await tester.runAsync(() => controller.login('3', '2468'));
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pump();
      expect(find.byKey(const Key('seller-lock')), findsOneWidget);
      expect(find.byKey(const Key('seller-lock-change')), findsNothing);
      expect(find.descendant(of: find.byKey(const Key('seller-lock')), matching: find.byKey(const Key('seller-code'))), findsOneWidget);
      // O cursor já está no código do vendedor.
      await tester.pump();
      expect(tester.widget<TextField>(find.byKey(const Key('seller-code'))).focusNode!.hasFocus, isTrue);

      await tester.enterText(find.byKey(const Key('seller-code')), '42');
      await tester.tap(find.byKey(const Key('seller-confirm')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('seller-lock')), findsNothing);
      expect(controller.cart.seller?.id, coupon.clerkId);
    });

    testWidgets('terminal com vendedor padrão abre direto na venda', (tester) async {
      late PosController controller;
      await tester.runAsync(() async => controller = await open(fixedSeller: coupon.clerkId));
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('seller-lock')), findsNothing);
      expect(controller.sellerLock, isFalse);
    });
  });

  group('totais com e sem desconto', () {
    final now = DateTime.utc(2026, 11, 24, 13);

    Future<PosController> open(WidgetTester tester) async {
      final database = discounts.seeded();
      addTearDown(database.close);
      final controller = build(database, now);
      await tester.runAsync(() async {
        await controller.login('3', '2468');
        controller.openShift(0);
      });
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PosScreen(controller: controller)));
      await tester.pumpAndSettle();
      return controller;
    }

    testWidgets('sem desconto: só os itens e o total, sem Subtotal nem economia', (tester) async {
      final controller = await open(tester);
      controller.scan('7890000000024');
      await tester.pumpAndSettle();
      expect(controller.cart.discountCents, 0);
      expect(find.byKey(const Key('cart-subtotal')), findsNothing);
      expect(find.byKey(const Key('cart-savings')), findsNothing);
      expect(find.textContaining('DESCONTOS'), findsNothing);
    });

    testWidgets('com desconto: Subtotal sem os descontos e, abaixo, Você economizou em destaque', (tester) async {
      final controller = await open(tester);
      controller.scan('7890000000017');
      controller.setQuantity(controller.cart.lines.single, 3000);
      await tester.pumpAndSettle();
      expect(controller.cart.discountCents, 300);
      expect(tester.widget<Text>(find.byKey(const Key('cart-subtotal'))).data, 'SUBTOTAL: R\$ 30,00');
      expect(find.descendant(of: find.byKey(const Key('cart-savings')), matching: find.text('VOCÊ ECONOMIZOU: R\$ 3,00')), findsOneWidget);
      expect(find.textContaining('DESCONTOS'), findsNothing);
      // O Subtotal vem antes (acima) da economia, e os dois acima do total.
      final subtotal = tester.getTopLeft(find.byKey(const Key('cart-subtotal'))).dy;
      final savings = tester.getTopLeft(find.byKey(const Key('cart-savings'))).dy;
      final total = tester.getTopLeft(find.byKey(const Key('total'))).dy;
      expect(subtotal < savings && savings < total, isTrue);
    });

    testWidgets('Pagamento e Lançar pagamento destacados, com o brilho na borda', (tester) async {
      final controller = await open(tester);
      expect(find.ancestor(of: find.byKey(const Key('pay')), matching: find.byType(GlowBorder)), findsOneWidget);
      expect(tester.widget<GlowBorder>(find.ancestor(of: find.byKey(const Key('pay')), matching: find.byType(GlowBorder))).active, isFalse);
      controller.scan('7890000000024');
      await tester.pumpAndSettle();
      expect(tester.widget<GlowBorder>(find.ancestor(of: find.byKey(const Key('pay')), matching: find.byType(GlowBorder))).active, isTrue);
      controller.startPayment();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('add-payment')), findsOneWidget);
      expect(tester.widget(find.byKey(const Key('add-payment'))), isA<FilledButton>());
      final glow = find.ancestor(of: find.byKey(const Key('add-payment')), matching: find.byType(GlowBorder));
      expect(tester.widget<GlowBorder>(glow).active, isTrue);
      // Pago tudo: o brilho do Lançar para (a vez é do Finalizar).
      controller.addPayment(Payment(method: PaymentMethod.cash, amountCents: controller.cart.totalCents));
      await tester.pumpAndSettle();
      expect(tester.widget<GlowBorder>(glow).active, isFalse);
    });
  });

  group('brilho na borda', () {
    Widget host({bool active = true}) => MaterialApp(
      home: Center(
        child: GlowBorder(active: active, child: const SizedBox(width: 160, height: 48)),
      ),
    );

    CustomPaint paint(WidgetTester tester) => tester.widget<CustomPaint>(find.byKey(const Key('glow-border')));

    testWidgets('com as animações ligadas, gira sem parar', (tester) async {
      tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
      await tester.pumpWidget(host());
      expect(paint(tester).foregroundPainter, isNotNull);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 3));
      expect(tester.binding.hasScheduledFrame, isTrue);
      expect(tester.takeException(), isNull);
      // Botão desligado: para e some o brilho.
      await tester.pumpWidget(host(active: false));
      expect(paint(tester).foregroundPainter, isNull);
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);
    });

    testWidgets('com "Mostrar animações" desligado no sistema, fica parado e sem brilho', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      await tester.pumpWidget(host());
      expect(paint(tester).foregroundPainter, isNull);
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);
      expect(find.byType(SizedBox), findsWidgets);
    });
  });
}
