import 'dart:convert';
import 'dart:io';

import 'package:farmaerp_pdv/fiscal/icp_brasil_roots.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('as raízes da ICP-Brasil (v5, v10, v11 e v12) entram no contexto TLS da Sefaz', () {
    expect(RegExp('-----BEGIN CERTIFICATE-----').allMatches(icpBrasilRootsPem), hasLength(4));
    final context = SecurityContext(withTrustedRoots: true);
    expect(() => context.setTrustedCertificatesBytes(utf8.encode(icpBrasilRootsPem)), returnsNormally);
  });
}
