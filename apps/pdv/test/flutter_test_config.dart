import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

/// Testes do PDV com "Mostrar animações" desligado, como o sistema pode pedir: o brilho que gira na
/// borda do botão Pagamento não para nunca e o pumpAndSettle esperaria para sempre. O teste que quer
/// ver a animação liga de volta (accessibilityFeaturesTestValue).
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
  });
  await testMain();
}
