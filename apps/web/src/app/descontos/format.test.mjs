import assert from "node:assert/strict";
import { test } from "node:test";
import { promotionDefaults, promotionFinalPrice, readDecimal } from "./format.ts";

test("padrões do novo desconto por produto: exclusiva, rede inteira, de hoje ao fim do mês (Brasília)", () => {
  assert.deepEqual(promotionDefaults(new Date("2026-12-15T22:43:00Z")), {
    stacking: "exclusive", branchId: "", start: "2026-12-15", end: "2026-12-31", reason: "",
  });
  // 01h UTC de 1º de março ainda é 28 de fevereiro em Brasília.
  assert.deepEqual(promotionDefaults(new Date("2027-03-01T01:00:00Z")).start, "2027-02-28");
  assert.deepEqual(promotionDefaults(new Date("2027-03-01T01:00:00Z")).end, "2027-02-28");
  assert.equal(promotionDefaults(new Date("2028-02-10T12:00:00Z")).end, "2028-02-29");
});

test("número com vírgula ou ponto; o resto não vale", () => {
  assert.equal(readDecimal("7,5"), 7.5);
  assert.equal(readDecimal("1.234,56"), 1234.56);
  assert.equal(readDecimal("10"), 10);
  assert.equal(readDecimal(" "), null);
  assert.equal(readDecimal("abc"), null);
  assert.equal(readDecimal("-3"), null);
});

test("preço final: percentual sobre o preço atual ou o preço promocional", () => {
  assert.equal(promotionFinalPrice(12.9, "percent", 15), 10.97);
  assert.equal(promotionFinalPrice(12.9, "price", 9.99), 9.99);
  assert.equal(promotionFinalPrice(null, "percent", 10), null);
  assert.equal(promotionFinalPrice(null, "price", 5), 5);
  assert.equal(promotionFinalPrice(10, "percent", 150), null);
  assert.equal(promotionFinalPrice(10, "percent", null), null);
});
