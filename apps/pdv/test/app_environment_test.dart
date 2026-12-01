import 'package:farmaerp_pdv/core/app_environment.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('isApiUrlAllowed', () {
    test('desenvolvimento aceita HTTP local', () {
      expect(isApiUrlAllowed('development', 'http://localhost:3001'), isTrue);
    });

    test('homologação e produção exigem HTTPS', () {
      for (final environment in ['homologation', 'production']) {
        expect(
          isApiUrlAllowed(environment, 'https://hom-api.exemplo.com.br'),
          isTrue,
        );
        expect(
          isApiUrlAllowed(environment, 'http://hom-api.exemplo.com.br'),
          isFalse,
        );
        expect(isApiUrlAllowed(environment, 'http://localhost:3001'), isFalse);
      }
    });

    test('ambiente desconhecido também exige HTTPS', () {
      expect(isApiUrlAllowed('outro', 'http://api.exemplo.com.br'), isFalse);
    });

    test('recusa endereço inválido em qualquer ambiente', () {
      expect(isApiUrlAllowed('development', ''), isFalse);
      expect(isApiUrlAllowed('production', 'nao-e-endereco'), isFalse);
    });
  });
}
