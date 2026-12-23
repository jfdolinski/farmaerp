import assert from "node:assert/strict";
import { test } from "node:test";
import { cellKey, fieldText, goalChanges, GROWTH, growthChanges, INDICATORS, readNumber, showGrowth, showValue } from "./goal-logic.ts";

const of = (id) => INDICATORS.find((i) => i.id === id);
const cell = (amount, extra = {}) => ({ base: 100, percent: 10, suggested: 110, amount, automatic: true, removed: false, ...extra });
const row = { branch_id: "f1", branch_name: "Centro", seller_id: null, seller_name: null, goals: { revenue: cell(110), sales: cell(5) } };

test("lê o número do jeito das telas", () => {
  const money = of("revenue").places;
  assert.equal(readNumber(" 1.234,50 ", money), 1234.5);
  assert.equal(readNumber("1234.5", money), 1234.5);
  assert.equal(readNumber("", money), null);
  for (const bad of ["x", "1,234", "-1", "1.23,4", "1,"]) assert.ok(Number.isNaN(readNumber(bad, money)), bad);
  assert.ok(Number.isNaN(readNumber("5,5", of("sales").places)));
  assert.equal(readNumber("-10", GROWTH), -10);
});

test("mostra o valor com a unidade e o percentual com sinal", () => {
  assert.equal(showValue(of("revenue"), 1234.5), "R$ 1.234,50");
  assert.equal(showValue(of("sales"), 4.43), "4");
  assert.equal(showValue(of("single_item_pct"), 25), "25,00%");
  assert.equal(showGrowth(10), "+10%");
  assert.equal(showGrowth(-7.5), "-7,5%");
  assert.equal(fieldText(1234.5, of("revenue").places), "1234,50");
  assert.equal(fieldText(null, GROWTH), "");
});

test("metas: envia só o que mudou, tira a vazia, volta à automática e aponta a inválida", () => {
  const key = (id) => cellKey(row, id);
  assert.deepEqual(goalChanges([row], { [key("revenue")]: { text: "110,00" } }), { changes: [], invalid: [] });
  const where = { branchId: "f1", sellerId: null };
  assert.deepEqual(goalChanges([row], { [key("revenue")]: { text: "" }, [key("sales")]: { automatic: true }, [key("avg_ticket")]: { text: "80" } }).changes, [
    { ...where, indicator: "revenue", amount: null },
    { ...where, indicator: "sales", automatic: true },
    { ...where, indicator: "avg_ticket", amount: 80 },
  ]);
  for (const [id, text] of [["revenue", "0"], ["sales", "1,5"], ["single_item_pct", "101"]]) {
    assert.deepEqual(goalChanges([row], { [key(id)]: { text } }), { changes: [], invalid: [key(id)] });
  }
});

test("crescimento: só o que mudou, da rede e da filial; vazio tira", () => {
  const sheet = { base: "previous_month", growth: { network: { revenue: 10, sales: 5 }, branches: { f1: { revenue: 20 } } } };
  assert.deepEqual(growthChanges(sheet, "previous_month", { "rede/revenue": "10", "rede/sales": "", "f1/revenue": "15", "f2/sales": "-3,5" }), {
    change: { network: { sales: null }, branches: { f1: { revenue: 15 }, f2: { sales: -3.5 } } },
    invalid: [],
  });
  assert.deepEqual(growthChanges(sheet, "last_year", {}).change, { base: "last_year" });
  assert.deepEqual(growthChanges(sheet, "previous_month", { "rede/revenue": "-100", "f1/revenue": "501" }).invalid, ["rede/revenue", "f1/revenue"]);
});
