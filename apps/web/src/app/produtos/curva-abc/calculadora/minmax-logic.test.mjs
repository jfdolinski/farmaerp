import assert from "node:assert/strict";
import { test } from "node:test";
import { daysText, DEFAULT_COVERAGE, draftOf, minMaxSteps, parseCoverage, stockText } from "./minmax-logic.ts";

const product = (extra) => ({
  id: "p", code: 1, name: "Produto", path: "Dep › Cat › Sub", curve: "A", average: 90, daysSource: "group", minDays: 5, maxDays: 10,
  minimum: 15, maximum: 30, stock: 12, status: "below", ...extra,
});

test("parseCoverage: confere os oito dias e a ordem mínimo até máximo", () => {
  assert.deepEqual(parseCoverage(draftOf(DEFAULT_COVERAGE)), { days: DEFAULT_COVERAGE });
  assert.match(parseCoverage(draftOf(null)).problem, /curva A/);
  assert.match(parseCoverage({ ...draftOf(DEFAULT_COVERAGE), cMax: "366" }).problem, /curva C/);
  assert.match(parseCoverage({ ...draftOf(DEFAULT_COVERAGE), dMin: "1,5" }).problem, /curva D/);
  assert.match(parseCoverage({ ...draftOf(DEFAULT_COVERAGE), bMin: "16" }).problem, /curva B, os dias de mínimo/);
  assert.deepEqual(parseCoverage({ ...draftOf(DEFAULT_COVERAGE), aMin: " 10 " }).days.aMin, 10);
});

test("daysText e draftOf", () => {
  assert.equal(daysText(5, 10), "5 a 10 dias");
  assert.equal(daysText(null, null), "—");
  assert.equal(draftOf(null).aMin, "");
  assert.equal(draftOf(DEFAULT_COVERAGE).dMax, "35");
});

test("minMaxSteps: a conta por extenso", () => {
  const steps = minMaxSteps(product({}));
  assert.equal(steps[0].formula, "90 ÷ 30 = 3");
  assert.match(steps[1].label, /Mínimo \(5 dias da curva A\)/);
  assert.match(steps[1].formula, /^3 × 5 = 15 → 15 /);
  assert.match(steps[2].formula, /^3 × 10 = 30 → 30 /);
  const rounded = minMaxSteps(product({ average: 7, curve: "D", minDays: 18, maxDays: 35, minimum: 5, maximum: 9 }));
  assert.match(rounded[1].formula, /= 4,2 → 5 /);
  assert.match(rounded[2].formula, /= 8,17 → 9 /);
  assert.match(minMaxSteps(product({ status: "no_curve", curve: null }))[0].formula, /não tem curva/);
  assert.match(minMaxSteps(product({ status: "no_days", minDays: null, maxDays: null }))[0].formula, /Dep › Cat › Sub não tem dias/);
  assert.match(minMaxSteps(product({ status: "no_days", path: null, minDays: null, maxDays: null }))[0].formula, /não está em uma subcategoria/);
  assert.match(minMaxSteps(product({ average: 0, minimum: 0, maximum: 0 }))[1].formula, /mínimo 0 e máximo 0/);
});

test("stockText: o estoque comparado com o mínimo e o máximo", () => {
  assert.match(stockText(product({})), /Faltam 3 para o mínimo e 18 para o máximo/);
  assert.match(stockText(product({ stock: 40, status: "above" })), /Sobram 10 acima/);
  assert.match(stockText(product({ stock: 20, status: "within" })), /entre o mínimo e o máximo/);
  assert.equal(stockText(product({ minimum: null, maximum: null, status: "no_days" })), "Estoque de agora: 12 un.");
});
