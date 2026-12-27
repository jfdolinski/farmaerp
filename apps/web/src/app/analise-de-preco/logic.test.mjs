import assert from "node:assert/strict";
import { test } from "node:test";
import { analysisRows, filterRows, inSituation, namesOf, NO_FILTERS } from "./logic.ts";

const product = (id, extra = {}) => ({
  id, code: 1, name: `Produto ${id}`, barcode: null, stock: 3, price: 12, cost: 6, margin: 50, department: "HIGIENE", category: "BANHO", curve: "A", ...extra,
});
const summary = (min, average, max, count = 3) => ({ count, min, average, max, latest: "2026-12-04T10:00:00.000Z" });
const found = new Map([
  ["a", { product_id: "a", all: summary(8, 10, 14), city: summary(12.5, 13, 14, 1) }],
  ["b", { product_id: "b", all: summary(20, 24, 30), city: null }],
]);

test("só entra produto com preço na cidade escolhida; diferença para a média em reais e em %", () => {
  const products = [product("a"), product("b"), product("c")];
  const all = analysisRows(products, found, "all");
  assert.deepEqual(all.map((r) => [r.id, r.difference, r.percent]), [["a", 2, 20], ["b", -12, -50]]);
  const city = analysisRows(products, found, "city");
  assert.deepEqual(city.map((r) => [r.id, r.difference, r.percent, r.market.count]), [["a", -1, -7.69, 1]]);
});

test("situação: acima, abaixo da média e abaixo do menor; igual à média não é nenhuma", () => {
  const row = (price) => analysisRows([product("a", { price })], found, "all")[0];
  assert.deepEqual(["above", "below", "lowest"].map((s) => inSituation(row(12), s)), [true, false, false]);
  assert.deepEqual(["above", "below", "lowest"].map((s) => inSituation(row(9), s)), [false, true, false]);
  assert.deepEqual(["above", "below", "lowest"].map((s) => inSituation(row(7.99), s)), [false, true, true]);
  assert.deepEqual(["above", "below", "lowest"].map((s) => inSituation(row(10), s)), [false, false, false]);
  // Sem o nosso preço não há comparação, mas o produto aparece sem filtro.
  assert.equal(row(null).difference, null);
  assert.equal(inSituation(row(null), "below"), false);
  assert.equal(inSituation(row(null), ""), true);
});

test("filtros somam; sem curva é uma escolha; categorias seguem o departamento", () => {
  const products = [product("a", { curve: null }), product("b", { department: "MEDICAMENTOS", category: null })];
  const rows = analysisRows(products, found, "all");
  const ids = (filters) => filterRows(rows, { ...NO_FILTERS, ...filters }).map((r) => r.id);
  assert.deepEqual(ids({}), ["a", "b"]);
  assert.deepEqual(ids({ curve: "none" }), ["a"]);
  assert.deepEqual(ids({ curve: "A", department: "HIGIENE" }), []);
  assert.deepEqual(ids({ category: "BANHO", situation: "above" }), ["a"]);
  assert.deepEqual(namesOf(products, "department"), ["HIGIENE", "MEDICAMENTOS"]);
  assert.deepEqual(namesOf(products, "category", "MEDICAMENTOS"), []);
});
