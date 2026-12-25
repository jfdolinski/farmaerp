import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:staff_app/api.dart';
import 'package:staff_app/errors.dart';
import 'package:staff_app/media.dart';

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

  test('avisos: informa e retira o endereço de aviso do aparelho com a sessão', () async {
    answer = (_) => http.Response('', 204);
    await api.registerPushDevice('abc', 'endereco-do-aparelho');
    expect([requests.last.method, requests.last.url.path, requests.last.headers['Authorization'], requests.last.body],
        ['POST', '/staff-app/push-device', 'Bearer abc', '{"token":"endereco-do-aparelho"}']);
    await api.unregisterPushDevice('abc');
    expect([requests.last.method, requests.last.url.path, requests.last.headers['Authorization']], ['POST', '/staff-app/push-device/remove', 'Bearer abc']);
  });

  test('uso do sistema: manda só o código da tela', () async {
    answer = (_) => http.Response('', 204);
    await api.recordScreen('abc', 'escala');
    expect([requests.last.url.path, requests.last.headers['Authorization'], requests.last.body],
        ['/screen-usage', 'Bearer abc', '{"app":"staff","screen":"escala"}']);
  });

  test('chamadas: consulta, liga, atende, manda recado e desliga com a sessão', () async {
    answer = (_) => json({'call': null});
    expect(await api.supportCall('abc'), isNull);
    expect([requests.last.method, requests.last.url.path, requests.last.headers['Authorization']], ['GET', '/staff-app/support/call', 'Bearer abc']);
    answer = (_) => json({'call': {'id': 'c1', 'status': 'ringing'}});
    expect((await api.supportCall('abc'))!['id'], 'c1');

    answer = (_) => json({'call': {'id': 'c1'}, 'iceServers': []});
    await api.startSupportCall('abc', id: 'c1', kind: 'video');
    expect([requests.last.method, requests.last.url.path, requests.last.body], ['POST', '/staff-app/support/calls', '{"id":"c1","kind":"video"}']);
    await api.answerSupportCall('abc', 'c1', accept: true);
    expect([requests.last.url.path, requests.last.body], ['/staff-app/support/calls/c1/answer', '{"accept":true}']);
    answer = (_) => json({'call': {'id': 'c1'}, 'signals': []});
    await api.supportCallState('abc', 'c1', after: 7);
    expect([requests.last.method, requests.last.url.toString()], ['GET', 'https://api.exemplo/staff-app/support/calls/c1?after=7']);
    answer = (_) => json({'seq': 8});
    await api.sendSupportCallSignal('abc', 'c1', kind: 'offer', payload: 'v=0');
    expect([requests.last.url.path, requests.last.body], ['/staff-app/support/calls/c1/signals', '{"kind":"offer","payload":"v=0"}']);
    await api.endSupportCall('abc', 'c1');
    expect([requests.last.method, requests.last.url.path], ['POST', '/staff-app/support/calls/c1/end']);
  });

  test('suporte: consulta só o que falta, manda o texto e o arquivo do anexo com a sessão', () async {
    answer = (_) => json({'unread': 3});
    expect(await api.supportUnread('abc'), 3);
    expect([requests.last.method, requests.last.url.path, requests.last.headers['Authorization']], ['GET', '/staff-app/support/unread', 'Bearer abc']);

    answer = (_) => json({'status': 'waiting', 'messages': []});
    await api.supportChat('abc', read: true);
    expect(requests.last.url.toString(), 'https://api.exemplo/staff-app/support?read=1');
    await api.supportChat('abc', after: 42, read: false);
    expect(requests.last.url.toString(), 'https://api.exemplo/staff-app/support?read=0&after=42');

    answer = (_) => json({'id': 'm1', 'seq': 43});
    await api.sendSupportText('abc', id: 'm1', body: 'Oi 😀');
    expect([requests.last.method, requests.last.url.path, jsonDecode(requests.last.body)], ['POST', '/staff-app/support/messages', {'id': 'm1', 'body': 'Oi 😀'}]);

    final directory = Directory.systemTemp.createTempSync('suporte');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/audio.m4a')..writeAsBytesSync(List.generate(5000, (index) => index % 251));
    answer = (_) => json({'id': 'm2', 'seq': 44, 'kind': 'audio'});
    final sent = await api.sendSupportFile('abc', id: 'm2', file: MediaFile(path: file.path, kind: 'audio', mime: 'audio/mp4', durationSeconds: 9));
    expect(sent['seq'], 44);
    expect(
      [requests.last.method, requests.last.url.toString(), requests.last.headers['Authorization'], requests.last.headers['Content-Type'], requests.last.bodyBytes.length],
      ['PUT', 'https://api.exemplo/staff-app/support/messages/m2/file?kind=audio&duration=9', 'Bearer abc', 'audio/mp4', 5000],
    );
    expect(requests.last.bodyBytes, file.readAsBytesSync());

    // Áudio acima de 5 minutos nem sai do celular; a recusa da central chega com o código dela.
    final before = requests.length;
    await expectLater(
      api.sendSupportFile('abc', id: 'm3', file: MediaFile(path: file.path, kind: 'audio', mime: 'audio/mp4', durationSeconds: 301)),
      throwsA(AppFailure.supportFileTooLarge),
    );
    expect(requests.length, before);
    answer = (_) => json({'code': 'FA594', 'message': 'Este tipo de arquivo não é aceito no suporte.', 'action': 'Envie imagem.'}, 415);
    await expectLater(
      api.sendSupportFile('abc', id: 'm4', file: MediaFile(path: file.path, kind: 'image', mime: 'image/gif')),
      throwsA(isA<AppFailure>().having((failure) => failure.code, 'code', 'FA594')),
    );

    final attachment = api.supportAttachment('abc', messageId: 'm2', kind: 'audio', durationSeconds: 9);
    expect([attachment.uri.toString(), attachment.headers, attachment.kind], ['https://api.exemplo/staff-app/support/messages/m2/file', {'Authorization': 'Bearer abc'}, 'audio']);
  });
}
