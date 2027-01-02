import 'dart:convert';

import 'package:door_counter_app/central.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late http.Request asked;
  HttpCentral central(int status, Object body) => HttpCentral(
    baseUrl: 'https://central.teste',
    version: '0.2.0',
    client: MockClient((request) async {
      asked = request;
      return http.Response.bytes(utf8.encode(body is String ? body : jsonEncode(body)), status);
    }),
  );

  test('troca o código pela chave', () async {
    final answer = await central(200, {'token': 'chave', 'name': 'BALCÃO', 'branch': 'CENTRO'}).link('K7M2-XQ9P');
    expect(answer, (token: 'chave', name: 'BALCÃO', branch: 'CENTRO', problem: null));
    expect(asked.url.toString(), 'https://central.teste/suri-contador/vincular');
    expect(jsonDecode(asked.body), {'code': 'K7M2-XQ9P', 'appVersion': '0.2.0'});
    expect((await central(422, {'code': 'FA474'}).link('x')).problem, LinkProblem.code);
    expect((await central(429, {'code': 'FA009'}).link('x')).problem, LinkProblem.connection);
    expect((await central(502, '<html>').link('x')).problem, LinkProblem.connection);
  });

  test('manda com a chave; só a própria central desliga o celular', () async {
    expect(await central(200, {'status': 'ok'}).send('chave', {'counting': true}), SendAnswer.ok);
    expect(asked.headers['authorization'], 'Bearer chave');
    expect(jsonDecode(asked.body), {'counting': true, 'appVersion': '0.2.0'});
    expect(await central(401, {'code': 'FA475'}).send('chave', {}), SendAnswer.unlinked);
    expect(await central(401, '<html>').send('chave', {}), SendAnswer.later);
    expect(await central(401, {'code': 'FA306'}).send('chave', {}), SendAnswer.later);
    expect(await central(500, {'code': 'FA001'}).send('chave', {}), SendAnswer.later);
  });
}
