import 'package:farmaerp_pdv/core/text_fold.dart';
import 'package:farmaerp_pdv/local/local_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

// Ajustes de desempenho do PDV que não podem mudar o resultado: a normalização do texto de busca,
// a configuração fiscal guardada em memória, os índices do banco local e a busca de produto por nome.

const branchId = '019a0000-0000-7000-8000-000000000005';
const seriesId = '019a0000-0000-7000-8000-0000000000a1';

PullItem fiscal(String name) => PullItem(
  type: 'fiscal',
  id: branchId,
  data: {
    'branch': {'id': branchId, 'name': name, 'state': 'SP'},
    'company': {'tax_regime': 1},
    'series': [
      {'id': seriesId, 'model': '65', 'series': 1, 'initial_number': 1, 'last_used_number': null},
    ],
  },
);

/// A normalização como era antes (um texto e uma expressão regular por letra): a referência.
String foldReference(String? value) {
  if (value == null || value.isEmpty) return '';
  const accents = {
    'á': 'a', 'à': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', 'å': 'a',
    'é': 'e', 'è': 'e', 'ê': 'e', 'ë': 'e',
    'í': 'i', 'ì': 'i', 'î': 'i', 'ï': 'i',
    'ó': 'o', 'ò': 'o', 'ô': 'o', 'õ': 'o', 'ö': 'o',
    'ú': 'u', 'ù': 'u', 'û': 'u', 'ü': 'u',
    'ç': 'c', 'ñ': 'n', 'ý': 'y', 'ÿ': 'y',
  };
  final buffer = StringBuffer();
  for (final rune in value.toLowerCase().runes) {
    final char = String.fromCharCode(rune);
    final plain = accents[char] ?? char;
    buffer.write(RegExp(r'[a-z0-9]').hasMatch(plain) ? plain : ' ');
  }
  return buffer.toString().replaceAll(RegExp(r' +'), ' ').trim();
}

String productId(int n) => '019a0000-0000-7000-8000-${n.toRadixString(16).padLeft(12, '0')}';

PullItem product(int n, String name, {String? ingredient, String? manufacturer}) => PullItem(
  type: 'product',
  id: productId(n),
  data: {
    'code': n,
    'name': name,
    'active_ingredient': ingredient,
    'manufacturer': manufacturer,
    'status': 'active',
    'price': 10.0,
    'fraction_quantity': 1.0,
    'batch_required': false,
    'barcodes': const [],
  },
);

void apply(LocalDatabase database, String until, List<PullItem> items) =>
    database.applyPage(PullPage(format: 1, until: until, items: items), now: DateTime.utc(2026, 12, 3));

/// A busca por pedaços como era antes: normaliza o texto de cada produto na hora da consulta.
const oldPieces =
    "SELECT p.name FROM product p WHERE pdv_fold(p.name || ' ' || COALESCE(p.active_ingredient, '') || ' ' || "
    "COALESCE(p.manufacturer, '')) LIKE ? ORDER BY pdv_fold(p.name) LIKE ? DESC, p.name LIMIT ?";

/// A busca inteira como era antes, para comparar: por palavras e, se faltar, por pedaços.
List<String> searchReference(Database raw, String query, {int limit = 30}) {
  final words = foldText(query).split(' ').where((word) => word.isNotEmpty).take(6).toList();
  if (words.isEmpty) return const [];
  final found = raw
      .select(
        'SELECT p.name FROM product_search f JOIN product p ON p.id = f.product_id '
        'WHERE product_search MATCH ? ORDER BY bm25(product_search, 0, 10, 4, 2), p.name LIMIT ?',
        [words.map((word) => '"$word"*').join(' '), limit],
      )
      .map((row) => row['name'] as String)
      .toList();
  if (found.length >= limit) return found;
  final pattern = '%${words.join('%')}%';
  for (final row in raw.select(oldPieces, [pattern, pattern, limit * 2])) {
    final name = row['name'] as String;
    if (!found.contains(name)) found.add(name);
    if (found.length >= limit) break;
  }
  return found;
}

/// Índice de texto e cadastro batendo: uma linha por produto, na posição guardada, com o texto atual.
void expectIndexConsistent(Database raw) {
  expect(
    raw.select('SELECT count(*) AS n FROM product_search').first['n'],
    raw.select('SELECT count(*) AS n FROM product').first['n'],
  );
  expect(
    raw.select(
      'SELECT count(*) AS n FROM product p LEFT JOIN product_search f ON f.rowid = p.search_rowid '
      "WHERE f.product_id IS NOT p.id OR f.name IS NOT p.name OR f.active_ingredient IS NOT p.active_ingredient "
      'OR f.manufacturer IS NOT p.manufacturer OR p.name_folded IS NOT pdv_fold(p.name) OR p.search_folded IS NOT '
      "pdv_fold(p.name || ' ' || COALESCE(p.active_ingredient, '') || ' ' || COALESCE(p.manufacturer, ''))",
    ).first['n'],
    0,
  );
}

const catalog = [
  ('Dipirona Sódica 500mg 10 comp', 'dipirona monoidratada', 'Medley'),
  ('DIPIRONA GOTAS 20ML', 'dipirona', 'EMS'),
  ('Novalgina 1g', 'Dipirona', 'Sanofi'),
  ('Amoxicilina + Clavulanato 875/125mg', 'amoxicilina', 'Eurofarma'),
  ('Ácido Acetilsalicílico 100mg', 'AAS', 'Bayer'),
  ('Água Oxigenada 10 vol. 100ml', null, 'Farmax'),
  ('Ômega-3 1000mg', 'óleo de peixe', null),
  ('Paracetamol 750mg', 'paracetamol', 'Medley'),
  ('Paracetamol Gotas 200mg/ml', 'paracetamol', 'EMS'),
  ('Vitamina C 1g efervescente', 'ácido ascórbico', 'Cimed'),
  ('Shampoo anticaspa 200ml', null, null),
  ('Fralda geriátrica G c/8', null, 'Bigfral'),
  ('Losartana Potássica 50mg', 'losartana', 'Neo Química'),
  ('Protetor Solar FPS50', null, 'La Roche-Posay'),
];

const queries = [
  'dipirona', 'dipi', 'DIPIRONA 500', 'pirona', 'oxigenada', 'agua', 'água vol', 'omega', 'mega 3', '875', '75/125',
  'medley', 'edley', 'paracetamol gotas', 'gotas', 'acido', 'cetil', 'vitamina c', 'ems', 'roche', 'posay fps',
  'potassica', 'neo quimica', 'xyz', 'a', 'g', '1g', 'c/8', '   ', 'dipirona medley', 'sanofi novalgina', 'mg',
];

void main() {
  group('busca de produto por nome', () {
    test('acha os mesmos produtos, na mesma ordem, que a busca de antes', () {
      final raw = LocalDatabase.migratedInMemory(36);
      final database = LocalDatabase.fromDatabase(raw);
      addTearDown(database.close);
      apply(database, '1', [
        for (var i = 0; i < catalog.length; i++)
          product(i + 1, catalog[i].$1, ingredient: catalog[i].$2, manufacturer: catalog[i].$3),
        // Muitos parecidos, para a busca passar do limite e a ordem contar.
        for (var i = 0; i < 80; i++) product(100 + i, 'Dipirona Genérica lote ${i.toString().padLeft(2, '0')}', manufacturer: 'Lab $i'),
      ]);
      for (final query in queries) {
        for (final limit in [30, 5]) {
          expect(
            database.searchSaleProducts(query, limit: limit).map((found) => found.name).toList(),
            searchReference(raw, query, limit: limit),
            reason: '"$query" com limite $limit',
          );
        }
      }
      expect(database.searchSaleProducts('pirona', limit: 200).map((found) => found.name), contains('Novalgina 1g'));
      expect(database.searchSaleProducts('edley'), hasLength(2));
    });

    test('produto gravado sem o texto normalizado continua sendo achado', () {
      final raw = LocalDatabase.migratedInMemory(36);
      final database = LocalDatabase.fromDatabase(raw);
      addTearDown(database.close);
      apply(database, '1', [product(1, 'Ácido Acetilsalicílico 100mg', manufacturer: 'Bayer')]);
      raw.execute('UPDATE product SET search_folded = NULL, name_folded = NULL');
      expect(database.searchSaleProducts('cetilsali'), hasLength(1));
      expect(database.searchSaleProducts('ayer'), hasLength(1));
    });

    test('o índice acompanha inclusão, mudança de nome, repetição, retirada e carga inteira', () {
      final raw = LocalDatabase.migratedInMemory(36);
      final database = LocalDatabase.fromDatabase(raw);
      addTearDown(database.close);
      apply(database, '1', [
        for (var i = 0; i < catalog.length; i++)
          product(i + 1, catalog[i].$1, ingredient: catalog[i].$2, manufacturer: catalog[i].$3),
      ]);
      expectIndexConsistent(raw);

      // Mudou de nome: o antigo deixa de achar, o novo acha, e não sobra linha repetida.
      apply(database, '2', [product(3, 'Dorflex 36 comp', ingredient: 'orfenadrina', manufacturer: 'Sanofi')]);
      expect(database.searchSaleProducts('novalgina'), isEmpty);
      expect(database.searchSaleProducts('dorflex').single.name, 'Dorflex 36 comp');
      expect(database.searchSaleProducts('orfenadrina'), hasLength(1));
      expectIndexConsistent(raw);

      // O mesmo produto várias vezes, inclusive na mesma página.
      apply(database, '3', [product(3, 'Dorflex 36 comp'), product(3, 'Dorflex 50 comp'), product(3, 'Dorflex 50 comp')]);
      expect(database.searchSaleProducts('dorflex').single.name, 'Dorflex 50 comp');
      expect(database.searchSaleProducts('orfenadrina'), isEmpty);
      expectIndexConsistent(raw);

      // Retirado: some da busca.
      apply(database, '4', [PullItem(type: 'product', id: productId(1))]);
      expect(database.searchSaleProducts('sodica'), isEmpty);
      expectIndexConsistent(raw);

      // Volta depois de retirado.
      apply(database, '5', [product(1, 'Dipirona Sódica 500mg 10 comp')]);
      expect(database.searchSaleProducts('sodica'), hasLength(1));
      expectIndexConsistent(raw);
    });

    test('banco da versão anterior: a atualização preenche o texto e refaz o índice', () {
      final raw = LocalDatabase.migratedInMemory(35);
      void old(int n, String name, String? ingredient, String? manufacturer) {
        raw.execute(
          'INSERT INTO product (id, code, name, active_ingredient, manufacturer, status, price_cents, fraction_milli, '
          "batch_required, seen_generation) VALUES (?, ?, ?, ?, ?, 'active', 1000, 1000, 0, 1)",
          [uuidBytes(productId(n)), n, name, ingredient, manufacturer],
        );
        raw.execute(
          'INSERT INTO product_search (product_id, name, active_ingredient, manufacturer) VALUES (?, ?, ?, ?)',
          [uuidBytes(productId(n)), name, ingredient, manufacturer],
        );
      }

      for (var i = 0; i < catalog.length; i++) {
        old(i + 1, catalog[i].$1, catalog[i].$2, catalog[i].$3);
      }
      // Sujeira que a versão anterior podia deixar: linha repetida e linha de produto que não existe mais.
      raw.execute("INSERT INTO product_search (product_id, name) VALUES (?, 'Dipirona repetida')", [uuidBytes(productId(1))]);
      raw.execute("INSERT INTO product_search (product_id, name) VALUES (?, 'Produto fantasma')", [uuidBytes(productId(999))]);

      final database = LocalDatabase.fromDatabase(raw);
      addTearDown(database.close);
      expect(database.schemaVersion, 43);
      expectIndexConsistent(raw);
      expect(database.searchSaleProducts('fantasma'), isEmpty);
      expect(database.searchSaleProducts('repetida'), isEmpty);
      for (final query in queries) {
        expect(database.searchSaleProducts(query).map((found) => found.name).toList(), searchReference(raw, query), reason: query);
      }
      // E segue funcionando com o que a sincronização traz depois.
      apply(database, '1', [product(2, 'Dipirona Gotas 10ml', ingredient: 'dipirona', manufacturer: 'EMS')]);
      expect(database.searchSaleProducts('20ml'), isEmpty);
      expectIndexConsistent(raw);
    });

    test('com trinta mil produtos, a busca que cai nos pedaços e a sincronização ficam mais rápidas', () {
      final raw = LocalDatabase.migratedInMemory(36);
      final database = LocalDatabase.fromDatabase(raw);
      addTearDown(database.close);
      const total = 30000;
      for (var start = 0; start < total; start += 5000) {
        apply(database, '${start + 1}', [
          for (var i = start; i < start + 5000; i++)
            product(i + 1, 'Medicamento Genérico Número $i 500mg', ingredient: 'princípio ativo $i', manufacturer: 'Laboratório ${i % 97}'),
        ]);
      }
      // "ero 2999" não começa palavra nenhuma: só os pedaços acham.
      const pattern = '%ero%2999%';
      int micros(void Function() run) {
        final watch = Stopwatch()..start();
        for (var i = 0; i < 5; i++) {
          run();
        }
        return watch.elapsedMicroseconds ~/ 5;
      }

      final before = micros(() => raw.select(oldPieces, [pattern, pattern, 60]));
      final after = micros(() => database.searchSaleProducts('ero 2999'));
      // 2999, 12999, 22999 e 29990 a 29999.
      expect(database.searchSaleProducts('ero 2999'), hasLength(13));
      expect(searchReference(raw, 'ero 2999'), database.searchSaleProducts('ero 2999').map((found) => found.name).toList());

      // Tirar do índice um produto: por product_id (antes) lê o índice inteiro; pela posição, não.
      final byId = micros(() => raw.select('SELECT count(*) FROM product_search WHERE product_id = ?', [uuidBytes(productId(15000))]));
      final update = Stopwatch()..start();
      apply(database, '90000', [for (var i = 0; i < 500; i++) product(i + 1, 'Medicamento Genérico Número $i 750mg')]);
      final perProduct = update.elapsedMicroseconds ~/ 500;
      expectIndexConsistent(raw);
      // ignore: avoid_print
      print('busca por pedaços: $before µs antes, $after µs agora; produto sincronizado: $perProduct µs (só achar no índice por product_id: $byId µs)');
      expect(after, lessThan(before));
      expect(perProduct, lessThan(byId));
    });
  });

  group('texto de busca', () {
    test('dá o mesmo resultado de antes em nomes de produto, sinais, acentos e casos de borda', () {
      const samples = [
        'Dipirona SÓDICA 500mg, ação!', '  espaço   no começo e no fim  ', 'ÁÀÂÃÄÅ éèêë ÍÌÎÏ óòôõö ÚÙÛÜ çñ ýÿ',
        'AMOXICILINA + CLAVULANATO 875/125MG C/14 COMP.', 'Vitamina C 1g (efervescente) — 10un', '---', '   ', 'a', '9',
        'Ômega-3 1000mg', 'PARACETAMOL\t750MG\nGOTAS', 'Çaçá', 'ÿ', 'ß e ø não têm par', 'emoji 💊 no meio', 'İstanbul',
        '500', 'a.b.c', '..a..', 'ÁGUA OXIGENADA 10 VOL. 100ML', '"aspas" e \'apóstrofo\'', '',
      ];
      for (final sample in samples) {
        expect(foldText(sample), foldReference(sample), reason: sample);
      }
      expect(foldText(null), '');
      expect(foldText('Dipirona SÓDICA 500mg, ação!'), 'dipirona sodica 500mg acao');
    });
  });

  group('configuração fiscal lida muitas vezes', () {
    test('a leitura acompanha o que a sincronização grava e apaga', () {
      final database = LocalDatabase.inMemory();
      addTearDown(database.close);
      expect(database.fiscal, isNull);
      database.applyPage(PullPage(format: 1, until: '1', items: [fiscal('Loja Centro')]), now: DateTime.utc(2026, 12, 2));
      expect((database.fiscal!['branch'] as Map)['name'], 'Loja Centro');
      // Lida de novo sem gravação no meio: o mesmo objeto, sem converter o JSON outra vez.
      expect(identical(database.fiscal, database.fiscal), isTrue);
      database.applyPage(PullPage(format: 1, until: '2', items: [fiscal('Loja Nova')]), now: DateTime.utc(2026, 12, 2));
      expect((database.fiscal!['branch'] as Map)['name'], 'Loja Nova');
      database.applyPage(
        PullPage(format: 1, until: '3', items: [PullItem(type: 'fiscal', id: branchId, data: null)]),
        now: DateTime.utc(2026, 12, 2),
      );
      expect(database.fiscal, isNull);
    });

    test('gravação desfeita não fica valendo na memória', () {
      final database = LocalDatabase.inMemory();
      addTearDown(database.close);
      database.applyPage(PullPage(format: 1, until: '1', items: [fiscal('Loja Centro')]), now: DateTime.utc(2026, 12, 2));
      expect(
        () => database.transaction(() {
          database.applyPage(PullPage(format: 1, until: '2', items: [fiscal('Loja Desfeita')]), now: DateTime.utc(2026, 12, 2));
          // Lida dentro da transação: enxerga o que acabou de ser gravado.
          expect((database.fiscal!['branch'] as Map)['name'], 'Loja Desfeita');
          throw StateError('falha depois de gravar');
        }),
        throwsStateError,
      );
      expect((database.fiscal!['branch'] as Map)['name'], 'Loja Centro');
    });

    test('gravação feita direto no banco, por fora das funções, também aparece na leitura seguinte', () {
      final raw = LocalDatabase.migratedInMemory(35);
      final database = LocalDatabase.fromDatabase(raw);
      addTearDown(database.close);
      database.applyPage(PullPage(format: 1, until: '1', items: [fiscal('Loja Centro')]), now: DateTime.utc(2026, 12, 2));
      expect((database.fiscal!['branch'] as Map)['name'], 'Loja Centro');
      raw.execute("UPDATE fiscal SET data = '{\"branch\":{\"name\":\"Por fora\"}}'");
      expect((database.fiscal!['branch'] as Map)['name'], 'Por fora');
      raw.execute('DELETE FROM fiscal');
      expect(database.fiscal, isNull);
    });

    test('quem lê não consegue alterar a configuração guardada', () {
      final database = LocalDatabase.inMemory();
      addTearDown(database.close);
      database.applyPage(PullPage(format: 1, until: '1', items: [fiscal('Loja Centro')]), now: DateTime.utc(2026, 12, 2));
      expect(() => database.fiscal!['branch'] = 'outra', throwsUnsupportedError);
    });
  });

  group('índices do banco local', () {
    test('a última versão tem os índices, e as consultas deles não varrem mais a tabela', () {
      final raw = LocalDatabase.migratedInMemory(34);
      final database = LocalDatabase.fromDatabase(raw);
      addTearDown(database.close);
      final indexes = raw.select("SELECT name FROM sqlite_master WHERE type = 'index'").map((row) => row['name']).toSet();
      expect(
        indexes,
        containsAll(['nfce_document_status_idx', 'sale_code_idx', 'sale_return_sale_idx', 'sale_return_code_idx', 'outbox_kind_idx']),
      );
      String plan(String sql) => raw.select('EXPLAIN QUERY PLAN $sql').map((row) => row['detail']).join(' | ');
      expect(plan("SELECT count(*), min(emitted_at) FROM nfce_document WHERE status = 'contingency'"), contains('nfce_document_status_idx'));
      expect(
        plan("SELECT * FROM nfce_document WHERE status IN ('contingency', 'pending') ORDER BY emitted_at LIMIT 10"),
        contains('nfce_document_status_idx'),
      );
      expect(plan("SELECT * FROM sale WHERE code = '1-000001' LIMIT 1"), contains('sale_code_idx'));
      expect(plan('SELECT SUM(total_cents) FROM sale_return WHERE sale_id = zeroblob(16)'), contains('sale_return_sale_idx'));
      expect(plan("SELECT * FROM sale_return WHERE code = 'D1' AND destination = 'cash' AND paid = 0 LIMIT 1"), contains('sale_return_code_idx'));
      expect(plan("SELECT payload FROM outbox WHERE kind = 'credit_payment'"), contains('outbox_kind_idx'));
    });
  });
}
