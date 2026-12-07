import assert from "node:assert/strict";
import { test } from "node:test";
import { dayText, decimal, parseDecimal, rangeText, weekdayText } from "./format.ts";

test("decimal: vírgula e sem zeros sobrando", () => {
  assert.equal(decimal(10), "10");
  assert.equal(decimal("0.01"), "0,01");
  assert.equal(decimal("64.2857"), "64,29");
  assert.equal(decimal("139.5", 1), "139,5");
  assert.equal(decimal("x"), "");
});

test("parseDecimal: aceita vírgula ou ponto, até duas casas", () => {
  assert.equal(parseDecimal("2,5"), 2.5);
  assert.equal(parseDecimal(" 0.01 "), 0.01);
  assert.equal(parseDecimal("10"), 10);
  assert.ok(Number.isNaN(parseDecimal("")));
  assert.ok(Number.isNaN(parseDecimal("1,234")));
  assert.ok(Number.isNaN(parseDecimal("-1")));
});

test("rangeText: a curva A não tem teto; as outras vão até a de cima", () => {
  assert.equal(rangeText("10.00", null), "10 ou mais por mês");
  assert.equal(rangeText("0.01", "2.00"), "de 0,01 a menos de 2 por mês");
});

test("dayText e weekdayText não dependem de fuso", () => {
  assert.equal(dayText("2026-11-20"), "20/11/2026");
  assert.equal(weekdayText("2026-11-20"), "sexta");
  assert.equal(weekdayText("2026-11-15"), "domingo");
});
