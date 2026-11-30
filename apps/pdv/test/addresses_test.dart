import 'package:farmaerp_pdv/customers/customer_service.dart';
import 'package:farmaerp_pdv/customers/postal_service.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:farmaerp_pdv/terminal/terminal_api.dart';
import 'package:flutter_test/flutter_test.dart';

import 'app_test.dart' show FakeApi;

// D1b: endereços e telefones do cliente no caixa, CEPs da cidade guardados aqui e a consulta de CEP
// e de rua (aqui primeiro, depois a central).
const customerId = '019a0000-0000-7000-8000-000000000032';

Map<String, dynamic> postal(String code, String street, {String district = 'Centro', String? id, String? at}) => {
  'id': ?id,
  'postal_code': code,
  'street': street,
  'district': district,
  'city': 'Curitiba',
  'city_code': '4106902',
  'state': 'PR',
  'updated_at': ?at,
};

void main() {
  late FakeApi api;
  late LocalDatabase database;
  late PostalService service;

  setUp(() {
    api = FakeApi();
    database = LocalDatabase.inMemory();
    service = PostalService(api: api, database: database, accessToken: () async => 'token-x');
  });
  tearDown(() => database.close());

  group('banco local', () {
    test('o cliente guarda os endereços e telefones como a central manda', () {
      database.saveCustomer(PullItem(type: 'customer', id: customerId, data: {
        'code': 7, 'person_type': 'individual', 'name': 'Cliente Exemplo', 'document': '11144477735',
        'addresses': [
          {'id': 'a1', 'label': 'work', 'street': 'Av. Sete', 'city': 'Curitiba', 'state': 'PR', 'is_primary': true},
          {'id': 'a2', 'label': 'home', 'street': 'Rua A', 'city': 'Curitiba', 'state': 'PR', 'is_primary': false},
        ],
        'phones': [{'id': 'p1', 'label': 'mobile', 'number': '41999990000', 'whatsapp': true, 'is_primary': true}],
      }));
      final saved = database.customerById(customerId)!;
      expect((saved['addresses'] as List).map((a) => (a as Map)['label']), ['work', 'home']);
      expect((saved['phones'] as List).single, containsPair('number', '41999990000'));
      // Cliente sem a lista (central antiga): listas vazias.
      database.saveCustomer(PullItem(type: 'customer', id: customerId, data: {'code': 7, 'person_type': 'individual', 'name': 'Cliente', 'document': '11144477735'}));
      expect(database.customerById(customerId)!['addresses'], isEmpty);
    });

    test('CEPs: guarda, acha pelo CEP e a rua pelo nome (sem acento, por partes, na cidade)', () {
      database.savePostalCodes([
        postal('80010000', 'Rua José Loureiro'),
        postal('80010010', 'Rua Marechal Deodoro'),
        {...postal('01001000', 'Praça da Sé'), 'city': 'São Paulo', 'city_code': '3550308', 'state': 'SP'},
        {'postal_code': 'errado', 'city': 'X', 'state': 'PR'},
      ]);
      expect(database.postalCodeLocal('80010-000'), containsPair('street', 'Rua José Loureiro'));
      expect(database.postalCodeLocal('99999999'), isNull);
      expect(database.searchStreetsLocal('4106902', 'mar deod').map((r) => r['postal_code']), ['80010010']);
      expect(database.searchStreetsLocal('4106902', 'jose'), hasLength(1));
      expect(database.searchStreetsLocal('3550308', 'jose'), isEmpty);
      expect(database.searchStreetsLocal('4106902', 'ru'), isEmpty);
      // Troca o que mudou.
      database.savePostalCodes([postal('80010000', 'Rua Nova')]);
      expect(database.postalCodeLocal('80010000'), containsPair('street', 'Rua Nova'));
    });
  });

  group('consulta de CEP e de rua', () {
    test('o CEP guardado aqui responde sem perguntar à central; o que falta vem dela e fica guardado', () async {
      database.savePostalCodes([postal('80010000', 'Rua José Loureiro')]);
      expect((await service.find('80010-000'))!.street, 'Rua José Loureiro');
      expect(api.postalLookups, 0);
      api.postalCodes['80020320'] = postal('80020320', 'Rua XV de Novembro');
      expect((await service.find('80020320'))!.street, 'Rua XV de Novembro');
      expect(api.postalLookups, 1);
      expect(database.postalCodeLocal('80020320'), isNotNull);
      // Não existe, CEP curto, ou sem internet: nada (o operador preenche à mão).
      expect(await service.find('11111111'), isNull);
      expect(await service.find('123'), isNull);
      api.postalFailure = const ApiException('FA001');
      expect(await service.find('22222222'), isNull);
      api.postalFailure = const ApiException('FA002');
      await expectLater(service.find('33333333'), throwsA(isA<ApiException>()));
    });

    test('rua pelo nome: guardadas aqui primeiro; sem nenhuma, a central (e guarda)', () async {
      api.streets.add(postal('80060000', 'Rua Amintas de Barros'));
      final found = await service.searchStreets(state: 'PR', city: 'Curitiba', cityCode: '4106902', query: 'amintas');
      expect(found.single.postalCode, '80060000');
      expect(database.postalCodeLocal('80060000'), isNotNull);
      api.streets.clear();
      expect((await service.searchStreets(state: 'PR', city: 'Curitiba', cityCode: '4106902', query: 'amintas')).single.street,
          'Rua Amintas de Barros');
      expect(await service.searchStreets(state: 'PR', city: 'Curitiba', cityCode: '41', query: 'amintas'), isEmpty);
      api.postalFailure = const ApiException('FA001');
      expect(await service.searchStreets(state: 'PR', city: 'Curitiba', cityCode: '4106902', query: 'inexistente'), isEmpty);
    });

    test('CEPs da cidade descem em partes e continuam de onde pararam', () async {
      api.cityCodes.addAll([
        postal('80010000', 'Rua A', id: 'c1', at: '2026-11-30 10:00:00.000001+00'),
        postal('80010010', 'Rua B', id: 'c2', at: '2026-11-30 10:00:00.000002+00'),
      ]);
      expect(await service.syncCity(), 2);
      expect(database.postalCursor, (at: '2026-11-30 10:00:00.000002+00', id: 'c2'));
      expect(database.postalCodeLocal('80010010'), containsPair('street', 'Rua B'));
      // Nada novo: não muda; o que entra depois desce na próxima.
      expect(await service.syncCity(), 0);
      api.cityCodes.add(postal('80010020', 'Rua C', id: 'c3', at: '2026-11-30 11:00:00+00'));
      expect(await service.syncCity(), 1);
      expect(database.postalCursor.id, 'c3');
    });

    test('a cidade da loja vem dos dados fiscais da filial', () {
      expect(service.branchCity, isNull);
    });
  });

  group('endereço e telefone pelo caixa', () {
    test('grava na central e o cliente atualizado fica guardado aqui', () async {
      final customers = CustomerService(api: api, database: database, accessToken: () async => 'token-x');
      api.customerData[customerId] = {'code': 7, 'person_type': 'individual', 'name': 'Cliente', 'document': '11144477735'};
      final data = await customers.saveContact(customerId: customerId, operatorId: 'op-1', kind: 'phone', data: {
        'label': 'work', 'number': '4133334444', 'whatsapp': false,
      });
      expect(api.savedContacts.single, containsPair('kind', 'phone'));
      expect((data['phones'] as List).single, containsPair('number', '4133334444'));
      expect((database.customerById(customerId)!['phones'] as List).single, containsPair('is_primary', true));
      api.createFailure = const ApiException('FA001');
      await expectLater(
        customers.saveContact(customerId: customerId, operatorId: 'op-1', kind: 'address', data: {}),
        throwsA(isA<ApiException>()),
      );
    });
  });
}
