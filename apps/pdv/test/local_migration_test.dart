import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('banco da versão 12 com devolução e item atualiza até a última sem perder nada', () {
    // A versão 13 refaz a tabela sale_return: com as chaves estrangeiras ligadas, o item da
    // devolução fazia a atualização falhar (FOREIGN KEY constraint failed no COMMIT).
    final raw = LocalDatabase.migratedInMemory(12);
    const now = '2026-11-20T10:00:00Z';
    raw.execute(
      "INSERT INTO sale_return (id, number, code, sale_id, sale_code, destination, total_cents, returned_at, created_at, updated_at) "
      "VALUES (zeroblob(16), 1, '1-000001', randomblob(16), '1-000009', 'credit', 500, ?, ?, ?)",
      [now, now, now],
    );
    raw.execute(
      'INSERT INTO sale_return_item (id, sale_return_id, sale_item_id, quantity_milli, amount_cents, created_at, updated_at) '
      'VALUES (randomblob(16), zeroblob(16), randomblob(16), 1000, 500, ?, ?)',
      [now, now],
    );
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, greaterThanOrEqualTo(14));
    expect(raw.select('SELECT count(*) AS n FROM sale_return_item').first['n'], 1);
    expect(raw.select('SELECT destination, total_cents, cashback_refund_cents FROM sale_return').first,
        {'destination': 'credit', 'total_cents': 500, 'cashback_refund_cents': 0});
    expect(raw.select('PRAGMA foreign_key_check'), isEmpty);
    expect(raw.select('PRAGMA foreign_keys').first.columnAt(0), 1);
  });

  test('referência quebrada depois da migração desfaz a migração inteira', () {
    final raw = LocalDatabase.migratedInMemory(12);
    const now = '2026-11-20T10:00:00Z';
    // Item de devolução apontando para devolução que não existe (só entra com as chaves desligadas).
    raw.execute('PRAGMA foreign_keys = OFF');
    raw.execute(
      'INSERT INTO sale_return_item (id, sale_return_id, sale_item_id, quantity_milli, amount_cents, created_at, updated_at) '
      'VALUES (randomblob(16), randomblob(16), randomblob(16), 1000, 500, ?, ?)',
      [now, now],
    );
    expect(() => LocalDatabase.fromDatabase(raw), throwsStateError);
    expect(raw.select('PRAGMA user_version').first.columnAt(0), 12);
    expect(raw.select('PRAGMA foreign_keys').first.columnAt(0), 1);
  });

  test('versão 20 com cliente atualiza para a 21: o cliente continua e ganha a inscrição e o indicador de IE', () {
    final raw = LocalDatabase.migratedInMemory(20);
    raw.execute("INSERT INTO customer (id, code, person_type, name, document, agreements, search_text, saved_at) VALUES (randomblob(16), 7, 'company', 'Empresa', '11222333000181', '[]', 'empresa', '2026-11-27T10:00:00Z')");
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(raw.select('SELECT name, state_registration, ie_indicator FROM customer').first, {'name': 'Empresa', 'state_registration': null, 'ie_indicator': null});
    raw.execute("UPDATE customer SET state_registration = '110042490114', ie_indicator = 1");
    expect(() => raw.execute('UPDATE customer SET ie_indicator = 3'), throwsA(anything));
  });

  test('versão 21 com NFC-e atualiza para a 22: as notas ficam como modelo 65, e a numeração é por modelo', () {
    final raw = LocalDatabase.migratedInMemory(21);
    const now = '2026-11-27T10:00:00Z';
    raw.execute(
      'INSERT INTO nfce_document (id, sale_id, series, number, access_key, environment, emission_type, status, xml, qr_code, '
      'consult_url, emitted_at, updated_at) '
      "VALUES (randomblob(16), randomblob(16), 1, 42, '35261111222333000181650010000000421000000019', 2, 1, 'authorized', "
      "'<nfeProc/>', 'qr', 'url', ?, ?)",
      [now, now],
    );
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(raw.select('SELECT model, number FROM nfce_document').first, {'model': '65', 'number': 42});
    // A NF-e com a mesma série e número entra; outra NFC-e com o mesmo número, não.
    raw.execute(
      'INSERT INTO nfce_document (id, sale_id, model, series, number, access_key, environment, emission_type, status, xml, qr_code, '
      'consult_url, emitted_at, updated_at) '
      "VALUES (randomblob(16), randomblob(16), '55', 1, 42, '35261111222333000181550010000000421000000019', 2, 1, 'pending', "
      "'<NFe/>', '', '', ?, ?)",
      [now, now],
    );
    expect(() => raw.execute(
      'INSERT INTO nfce_document (id, sale_id, model, series, number, access_key, environment, emission_type, status, xml, qr_code, '
      'consult_url, emitted_at, updated_at) '
      "VALUES (randomblob(16), randomblob(16), '65', 1, 42, 'outra', 2, 1, 'pending', '<NFe/>', '', '', ?, ?)",
      [now, now],
    ), throwsA(anything));
    // NF-e não entra em contingência offline (tpEmis 9).
    expect(() => raw.execute(
      'INSERT INTO nfce_document (id, sale_id, model, series, number, access_key, environment, emission_type, status, xml, qr_code, '
      'consult_url, emitted_at, updated_at) '
      "VALUES (randomblob(16), randomblob(16), '55', 1, 43, 'mais-outra', 2, 9, 'contingency', '<NFe/>', '', '', ?, ?)",
      [now, now],
    ), throwsA(anything));
  });

  test('versão 18 com cliente atualiza para a 19: o cliente continua e ganha a curva ABC', () {
    final raw = LocalDatabase.migratedInMemory(18);
    raw.execute("INSERT INTO customer (id, code, person_type, name, document, agreements, search_text, saved_at) VALUES (randomblob(16), 7, 'individual', 'Cliente', '11144477735', '[]', 'cliente', '2026-11-27T10:00:00Z')");
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(raw.select('SELECT name, abc_curve FROM customer').first, {'name': 'Cliente', 'abc_curve': null});
    raw.execute("UPDATE customer SET abc_curve = 'A'");
    expect(() => raw.execute("UPDATE customer SET abc_curve = 'D'"), throwsA(anything));
  });

  test('versão 17 com NFC-e atualiza para a 18 sem perder as notas, e a nota pode ficar cancelada', () {
    final raw = LocalDatabase.migratedInMemory(17);
    const now = '2026-11-26T10:00:00Z';
    raw.execute(
      'INSERT INTO nfce_document (id, sale_id, series, number, access_key, environment, emission_type, status, protocol, xml, qr_code, '
      'consult_url, emitted_at, authorized_at, attempts, updated_at) '
      "VALUES (randomblob(16), randomblob(16), 4, 42, '35261111222333000181650040000000421000000019', 2, 1, 'authorized', "
      "'135260000000123', '<nfeProc/>', 'qr', 'url', ?, ?, 1, ?)",
      [now, now, now],
    );
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(raw.select('SELECT number, status, protocol FROM nfce_document').first, {'number': 42, 'status': 'authorized', 'protocol': '135260000000123'});
    raw.execute("UPDATE nfce_document SET status = 'canceled'");
    expect(raw.select('SELECT status FROM nfce_document').first['status'], 'canceled');
    expect(() => raw.execute("UPDATE nfce_document SET status = 'outra'"), throwsA(anything));
    expect(raw.select('PRAGMA foreign_keys').first.columnAt(0), 1);
  });

  test('versão 26 atualiza para a 27: o produto ganha o custo e a próxima descida refaz a cópia, sem parar o caixa', () {
    final raw = LocalDatabase.migratedInMemory(26);
    raw.execute("INSERT INTO sync_state (key, value) VALUES ('format', '9'), ('cursor', '123'), ('initial_load_done', '1')");
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    final state = database.syncState;
    // Formato diferente do da central: a descida refaz a cópia; o caixa continua liberado.
    expect([state.format, state.cursor, state.initialLoadDone], [0, '123', true]);
    expect(raw.select('SELECT average_cost_cents FROM product'), isEmpty);
  });

  test('versão 30 atualiza para a 31: o produto ganha o tipo (revenda) e a próxima descida refaz a cópia', () {
    final raw = LocalDatabase.migratedInMemory(30);
    raw.execute("INSERT INTO sync_state (key, value) VALUES ('format', '3'), ('cursor', '77'), ('initial_load_done', '1')");
    raw.execute(
      "INSERT INTO product (id, code, name, status, fraction_milli, batch_required, seen_generation) VALUES (randomblob(16), 1, 'Antigo', 'active', 1000, 0, 1)",
    );
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(raw.select('SELECT kind FROM product').single['kind'], 'resale');
    final state = database.syncState;
    expect([state.format, state.cursor, state.initialLoadDone], [0, '77', true]);
  });

  test('versão 33 atualiza para a 34: formas de pagamento começam vazias e a próxima descida refaz a cópia', () {
    final raw = LocalDatabase.migratedInMemory(33);
    raw.execute("INSERT INTO sync_state (key, value) VALUES ('format', '10'), ('cursor', '88'), ('initial_load_done', '1')");
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(database.paymentForms, isEmpty);
    final state = database.syncState;
    // Mesmo já no formato da central, a descida refaz a cópia para trazer as formas.
    expect([state.format, state.cursor, state.initialLoadDone], [0, '88', true]);
  });

  test('versão 31 atualiza para a 32: a venda em andamento passa a ficar guardada (começa vazia)', () {
    final database = LocalDatabase.fromDatabase(LocalDatabase.migratedInMemory(31));
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(database.openCart, isNull);
    database.saveOpenCart('{"lines": []}', now: DateTime.utc(2026, 11, 30));
    expect(database.openCart, {'lines': []});
    database.clearOpenCart();
    expect(database.openCart, isNull);
  });

  test('versão 32 atualiza para a 33: os pedidos de reenvio da nota atendidos ficam guardados', () {
    final database = LocalDatabase.fromDatabase(LocalDatabase.migratedInMemory(32));
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(database.nfceRequestDone('r1'), isFalse);
    database.markNfceRequestDone('r1', now: DateTime.utc(2026, 11, 30));
    database.markNfceRequestDone('r1', now: DateTime.utc(2026, 11, 30, 1));
    expect(database.nfceRequestDone('r1'), isTrue);
  });

  test('versão 38 atualiza para a 39: o lote ganha o código de barras e o caixa acha o produto por ele', () {
    final raw = LocalDatabase.migratedInMemory(38);
    raw.execute(
      "INSERT INTO product (id, code, name, status, price_cents, fraction_milli, batch_required, seen_generation) "
      "VALUES (zeroblob(16), 9, 'Produto Fictício', 'active', 1000, 1000, 1, 1)",
    );
    raw.execute("INSERT INTO stock_batch (id, product_id, number, expires_on, quantity_milli) VALUES (randomblob(16), zeroblob(16), 'L1', '2030-01-31', 1000)");
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    // O lote que já estava fica sem código até a próxima descida (o formato novo recarrega tudo).
    expect(raw.select('SELECT barcode FROM stock_batch').single['barcode'], isNull);
    raw.execute("UPDATE stock_batch SET barcode = '2900000000018'");
    expect(database.saleProductByCode('2900000000018')?.batchNumber, 'L1');
  });

  test('versão 39 atualiza para a 40: o produto ganha a curva ABC, vazia até a central mandar', () {
    final raw = LocalDatabase.migratedInMemory(39);
    raw.execute(
      "INSERT INTO product (id, code, name, status, price_cents, fraction_milli, batch_required, seen_generation) "
      "VALUES (zeroblob(16), 9, 'Produto Fictício', 'active', 1000, 1000, 0, 1)",
    );
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(raw.select('SELECT abc_curve FROM product').single['abc_curve'], isNull);
    raw.execute("UPDATE product SET abc_curve = 'D'");
    expect(() => raw.execute("UPDATE product SET abc_curve = 'E'"), throwsA(anything));
  });

  test('versão 43 atualiza para a 44: o cliente ganha os médicos, e a próxima descida refaz a cópia', () {
    final raw = LocalDatabase.migratedInMemory(43);
    raw.execute("INSERT INTO sync_state (key, value) VALUES ('format', '9') ON CONFLICT (key) DO UPDATE SET value = excluded.value");
    final database = LocalDatabase.fromDatabase(raw);
    addTearDown(database.close);
    expect(database.schemaVersion, 44);
    expect(raw.select('SELECT count(*) AS n FROM customer').single['n'], 0);
    expect(raw.select("SELECT dflt_value FROM pragma_table_info('customer') WHERE name = 'prescribers'").single['dflt_value'], "'[]'");
    expect(database.syncState.format, 0);
  });

  test('versão 26 sem descida ainda: nada a refazer', () {
    final database = LocalDatabase.fromDatabase(LocalDatabase.migratedInMemory(26));
    addTearDown(database.close);
    expect(database.syncState.format, isNull);
  });
}
