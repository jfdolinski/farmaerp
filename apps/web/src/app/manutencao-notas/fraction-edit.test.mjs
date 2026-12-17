import assert from "node:assert/strict";
import { test } from "node:test";
import { fractionChanges, fractionInput, parseFraction, stockAfter } from "./fraction-edit.ts";

test("fracionamento com vírgula ou ponto, maior que zero, até 3 casas", () => {
  assert.equal(parseFraction("10"), 10);
  assert.equal(parseFraction(" 2,5 "), 2.5);
  assert.equal(parseFraction("1.333"), 1.333);
  assert.equal(parseFraction("0"), null);
  assert.equal(parseFraction("1,2345"), null);
  assert.equal(parseFraction("-1"), null);
  assert.equal(parseFraction("abc"), null);
  assert.equal(parseFraction("10000000"), null);
  assert.equal(parseFraction("9999999,999"), 9999999.999);
});

test("estoque depois = quantidade da nota × fracionamento, com 3 casas", () => {
  assert.equal(stockAfter("2.0000", 5), 10);
  assert.equal(stockAfter("3", 1.333), 3.999);
  assert.equal(stockAfter("0.333", 1.5), 0.5);
});

test("só vão os itens que mudaram; inválido aponta o item", () => {
  const items = [
    { id: "a", item_number: 1, quantity: "2", fraction: "10.000" },
    { id: "b", item_number: 2, quantity: "3", fraction: "1.000" },
    { id: "c", item_number: 3, quantity: "1", fraction: "5.000" },
  ];
  assert.deepEqual(fractionChanges(items, { a: "10", b: "2,5", c: "" }), { ok: true, items: [{ itemId: "b", fraction: 2.5 }] });
  assert.deepEqual(fractionChanges(items, {}), { ok: true, items: [] });
  assert.deepEqual(fractionChanges(items, { a: "0", b: "2", c: "x" }), { ok: false, invalid: [1, 3] });
});

test("fracionamento no campo, sem zeros à direita", () => {
  assert.equal(fractionInput("10.000"), "10");
  assert.equal(fractionInput("2.500"), "2,5");
  assert.equal(fractionInput(null), "");
});
