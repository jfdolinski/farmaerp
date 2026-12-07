import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:staff_app/api.dart';
import 'package:staff_app/errors.dart';

void main() {
  final requests = <http.Request>[];
  late http.Response Function(http.Request request) answer;
  late HttpStaffApi api;

  http.Response json(Object body, [int status = 200]) =>
      http.Response.bytes(utf8.encode(jsonEncode(body)), status, headers: {'content-type': 'application/json; charset=utf-8'});

  setUp(() {
    requests.clear();
    api = HttpStaffApi(
      baseUrl: 'https://api.exemplo',
      client: MockClient((request) async {
        requests.add(request);
        return answer(request);
      }),
    );
  });

  test('entrar com o código de vínculo manda o código e devolve o token', () async {
    answer = (_) => json({'token': 'do-codigo', 'mustChangePassword': false});
    final session = await api.linkLogin('K7QM-2XRP');
    expect([session.token, session.mustChangePassword], ['do-codigo', false]);
    expect([requests.single.method, requests.single.url.path, jsonDecode(requests.single.body), requests.single.headers['Authorization']], [
      'POST', '/staff-app/link/redeem', {'code': 'K7QM-2XRP'}, null,
    ]);
    answer = (_) => json({'mustChangePassword': false});
    await expectLater(api.linkLogin('K7QM-2XRP'), throwsA(AppFailure.unexpected));
  });

  test('entrar manda e-mail e senha e devolve o token; as consultas levam a sessão', () async {
    answer = (_) => json({'token': 'abc', 'mustChangePassword': true});
    final session = await api.login('ana@loja.com', 'segredo-123');
    expect([session.token, session.mustChangePassword], ['abc', true]);
    expect([requests.single.method, requests.single.url.path, jsonDecode(requests.single.body)], [
      'POST', '/auth/login', {'email': 'ana@loja.com', 'password': 'segredo-123', 'client': 'staff-app'},
    ]);

    answer = (_) => json({'targets': []});
    await api.targets('abc', '2026-12');
    expect([requests.last.method, requests.last.url.toString(), requests.last.headers['Authorization']], [
      'GET', 'https://api.exemplo/admin/sales-targets?month=2026-12', 'Bearer abc',
    ]);
    await api.commissions('abc', '2026-12-01', '2026-12-31');
    expect(requests.last.url.toString(), 'https://api.exemplo/admin/commissions?from=2026-12-01&to=2026-12-31');
    await api.commissionStatement('abc', 'id-1', '2026-12-01', '2026-12-31');
    expect(requests.last.url.path, '/admin/commissions/id-1');
    await api.revenueGoals('abc', '2026-12');
    expect(requests.last.url.toString(), 'https://api.exemplo/admin/dashboard/goals?month=2026-12');
  });

  test('quem entrou: nome, permissões e troca de senha pendente', () async {
    answer = (_) => json({'userId': 'u1', 'name': 'Ana Conceição', 'permissions': ['sales.view'], 'mustChangePassword': false});
    final user = await api.me('abc');
    expect([user.id, user.name, user.can('sales.view'), user.can('goals.manage'), user.mustChangePassword], ['u1', 'Ana Conceição', true, false, false]);
  });

  test('erro da central vem com a mensagem, a ação e a referência; sem resposta, FA001', () async {
    answer = (_) => json({'code': 'FA401', 'message': 'E-mail ou senha incorretos.', 'action': 'Confira os dados.', 'traceId': '01a240b7-fde5-73da'}, 401);
    await expectLater(
      api.login('a@b.c', 'x'),
      throwsA(isA<AppFailure>()
          .having((e) => e.code, 'code', 'FA401')
          .having((e) => e.message, 'message', 'E-mail ou senha incorretos.')
          .having((e) => e.reference, 'reference', 'Código FA401 · Ref. 01a240b7')),
    );
    answer = (_) => http.Response('<html>', 502);
    await expectLater(api.me('abc'), throwsA(isA<AppFailure>().having((e) => e.code, 'code', 'FA000')));
    answer = (_) => throw http.ClientException('sem rede');
    await expectLater(api.me('abc'), throwsA(isA<AppFailure>().having((e) => e.code, 'code', 'FA001')));
  });

  test('versão mínima: a da central, ou nenhuma exigência', () async {
    answer = (_) => json({'minVersion': '1.4.0'});
    expect(await api.minVersion(), '1.4.0');
    expect(requests.single.headers.containsKey('Authorization'), isFalse);
    answer = (_) => json(<String, dynamic>{});
    expect(await api.minVersion(), '0.0.0');
  });
}
