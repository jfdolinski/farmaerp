// Regras da tabela das listas. Roda com `npm test -w apps/web` (o Node lê o TypeScript direto).
import assert from "node:assert/strict";
import { test } from "node:test";
import {
  alignColumn,
  alignOf,
  defaultPrefs,
  moveColumn,
  onScrollbar,
  pageOf,
  parsePrefs,
  searchRows,
  sortRows,
  toggleColumn,
  visibleColumns,
} from "./data-table-logic.ts";

const columns = [
  { id: "number", label: "Nota", text: (r) => String(r.number), sort: (r) => r.number, numeric: true },
  { id: "supplier", label: "Fornecedor", text: (r) => r.supplier, sort: (r) => r.supplier },
  { id: "cnpj", label: "CNPJ", text: (r) => r.cnpj, sort: (r) => r.cnpj },
  { id: "key", label: "Chave", text: (r) => r.key, sort: (r) => r.key, hidden: true },
];
const rows = [
  { number: 10, supplier: "Distribuidora São João", cnpj: "11.222.333/0001-81", key: "4126" },
  { number: 2, supplier: "Medicamentos Paraná", cnpj: "44.555.666/0001-00", key: "3599" },
  { number: 33, supplier: "Drogaria Joana", cnpj: "77.888.999/0001-10", key: "4127" },
];

test("pesquisa única: todas as colunas visíveis, sem acento, cada palavra, CNPJ com ou sem pontuação", () => {
  const visible = visibleColumns(columns, defaultPrefs(columns));
  const numbers = (query) => searchRows(rows, visible, query).map((r) => r.number);
  assert.deepEqual(numbers(""), [10, 2, 33]);
  assert.deepEqual(numbers("sao"), [10]);
  assert.deepEqual(numbers("PARANA"), [2]);
  assert.deepEqual(numbers("jo"), [10, 33]);
  assert.deepEqual(numbers("jo drogaria"), [33]);
  assert.deepEqual(numbers("11222333000181"), [10]);
  assert.deepEqual(numbers("44.555.666"), [2]);
  // Busca em todas as colunas: "33" acha a nota 33 e o CNPJ com "333".
  assert.deepEqual(numbers("33"), [10, 33]);
  // Coluna oculta não entra na pesquisa.
  assert.deepEqual(numbers("4126"), []);
  const all = visibleColumns(columns, toggleColumn(defaultPrefs(columns), "key"));
  assert.deepEqual(searchRows(rows, all, "4126").map((r) => r.number), [10]);
});

test("ordem: número como número, texto em português, crescente e decrescente", () => {
  assert.deepEqual(sortRows(rows, columns[0], false).map((r) => r.number), [2, 10, 33]);
  assert.deepEqual(sortRows(rows, columns[0], true).map((r) => r.number), [33, 10, 2]);
  assert.deepEqual(sortRows(rows, columns[1], false).map((r) => r.number), [10, 33, 2]);
});

test("páginas: 10 por padrão, presa entre a primeira e a última; 0 é todas", () => {
  assert.equal(defaultPrefs(columns).pageSize, 10);
  assert.deepEqual(pageOf(57, 10, 1), { page: 1, pages: 6, start: 0, end: 10 });
  assert.deepEqual(pageOf(57, 10, 6), { page: 6, pages: 6, start: 50, end: 57 });
  assert.deepEqual(pageOf(57, 10, 9), { page: 6, pages: 6, start: 50, end: 57 });
  assert.deepEqual(pageOf(57, 0, 3), { page: 1, pages: 1, start: 0, end: 57 });
  assert.deepEqual(pageOf(0, 20, 1), { page: 1, pages: 1, start: 0, end: 0 });
});

test("colunas: ocultar e mostrar, nunca todas ocultas; mover por seta e por arrasto", () => {
  let prefs = defaultPrefs(columns);
  assert.deepEqual(visibleColumns(columns, prefs).map((c) => c.id), ["number", "supplier", "cnpj"]);
  prefs = toggleColumn(prefs, "supplier");
  prefs = toggleColumn(prefs, "cnpj");
  assert.deepEqual(visibleColumns(columns, prefs).map((c) => c.id), ["number"]);
  assert.equal(toggleColumn(prefs, "number"), prefs);
  prefs = toggleColumn(prefs, "key");
  prefs = moveColumn(prefs, "key", 0);
  assert.deepEqual(visibleColumns(columns, prefs).map((c) => c.id), ["key", "number"]);
  prefs = moveColumn(prefs, "number", prefs.order.indexOf("number") - 1);
  assert.deepEqual(prefs.order, ["number", "key", "supplier", "cnpj"]);
  assert.equal(moveColumn(prefs, "number", -5), prefs);
});

test("preferências guardadas: estragadas valem o padrão; coluna que sumiu sai e coluna nova entra", () => {
  assert.deepEqual(parsePrefs(null, columns), defaultPrefs(columns));
  assert.deepEqual(parsePrefs("{lixo", columns), defaultPrefs(columns));
  assert.deepEqual(parsePrefs("42", columns), defaultPrefs(columns));
  const saved = JSON.stringify({ pageSize: 40, order: ["cnpj", "velha", "number"], hidden: ["number", "velha"] });
  const prefs = parsePrefs(saved, columns);
  assert.equal(prefs.pageSize, 40);
  assert.deepEqual(prefs.order, ["cnpj", "number", "supplier", "key"]);
  // "supplier" não estava guardada: visível como no padrão; "key" é nova e começa oculta.
  assert.deepEqual(prefs.hidden, ["number", "key"]);
  assert.equal(parsePrefs(JSON.stringify({ pageSize: 7 }), columns).pageSize, 10);
  assert.equal(parsePrefs(JSON.stringify({ pageSize: 0 }), columns).pageSize, 0);
  // Tudo oculto no que foi guardado: a primeira volta.
  const none = parsePrefs(JSON.stringify({ order: ["number", "supplier", "cnpj", "key"], hidden: ["number", "supplier", "cnpj", "key"] }), columns);
  assert.deepEqual(visibleColumns(columns, none).map((c) => c.id), ["number"]);
});

test("alinhamento: esquerda e direita ficam guardados, centralizado é o padrão, lixo é ignorado", () => {
  const base = defaultPrefs(columns);
  assert.equal(alignOf(base, "cnpj"), "center");
  const left = alignColumn(base, "cnpj", "left");
  assert.equal(alignOf(parsePrefs(JSON.stringify(left), columns), "cnpj"), "left");
  assert.deepEqual(alignColumn(left, "cnpj", "center").align, {});
  const odd = parsePrefs(JSON.stringify({ ...base, align: { cnpj: "torto", velha: "left", number: "right" } }), columns);
  assert.deepEqual(odd.align, { number: "right" });
  // Preferência guardada antes desta opção continua valendo.
  assert.deepEqual(parsePrefs(JSON.stringify({ pageSize: 20, order: base.order, hidden: [] }), columns).align, {});
});

test("barra de rolagem: clique nela não conta como clique fora do editor", () => {
  // Área de 300 x 200 com barra de 12 px à direita e embaixo.
  assert.equal(onScrollbar(305, 50, 300, 200), true);
  assert.equal(onScrollbar(50, 205, 300, 200), true);
  assert.equal(onScrollbar(150, 100, 300, 200), false);
  // Elemento sem tamanho (inline): nunca é barra.
  assert.equal(onScrollbar(10, 10, 0, 0), false);
});
