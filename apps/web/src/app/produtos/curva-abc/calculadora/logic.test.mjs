import assert from "node:assert/strict";
import { test } from "node:test";
import { averageText, gapText, inputProblem, movement, nextCurve, verdictText, workingDaysText } from "./logic.ts";

const product = (extra) => ({
  id: "p", code: 1, name: "Produto", category: null, quantity: 20, average: 5, currentCurve: "B", simulatedCurve: "B",
  categoryRule: false, aMin: 10, bMin: 5, cMin: 2, dMin: 0.01, ...extra,
});
const input = (extra) => ({
  periodDays: "120", endOn: "2026-12-06", aMin: "10", bMin: "5", cMin: "2", dMin: "0,01", calendar: {}, search: "", onlyChanged: false, ...extra,
});

test("nextCurve: sobe uma curva por vez; A é o topo", () => {
  assert.equal(nextCurve(null), "D");
  assert.equal(nextCurve("D"), "C");
  assert.equal(nextCurve("B"), "A");
  assert.equal(nextCurve("A"), null);
});

test("gapText: unidades que faltam no período para a curva de cima", () => {
  // Para A: 10 × 120 ÷ 30 = 40 no período; vendeu 20, faltam 20.
  assert.equal(gapText(product({}), 120), "20 un para A");
  assert.equal(gapText(product({ simulatedCurve: "A" }), 120), "no topo");
  assert.equal(gapText(product({ simulatedCurve: null, quantity: 0, average: 0 }), 120), "0,04 un para D");
  // Faixas da subcategoria valem para o produto dela.
  assert.equal(gapText(product({ aMin: 6 }), 120), "4 un para A");
  assert.equal(gapText(product({}), 0), "—");
});

test("movement: compara a curva gravada com a simulada", () => {
  assert.equal(movement(product({ simulatedCurve: "A" })), "up");
  assert.equal(movement(product({ simulatedCurve: null })), "down");
  assert.equal(movement(product({})), "same");
  assert.equal(movement(product({ currentCurve: null, simulatedCurve: "D" })), "up");
});

test("contas por extenso", () => {
  assert.equal(workingDaysText({ fullDays: 86, halfDays: 17, closedDays: 17, workingDays: 94.5 }), "86 dias normais × 1 + 17 de meio período × 0,5 + 17 fechados × 0 = 94,5 dias úteis");
  assert.equal(averageText(product({}), 120), "20 ÷ 120 × 30 = 5");
  assert.equal(verdictText(product({})), "5 é maior ou igual a 5 e menor que 10: curva B.");
  assert.equal(verdictText(product({ simulatedCurve: "A", average: 12.5 })), "12,5 é maior ou igual a 10: curva A.");
  assert.equal(verdictText(product({ simulatedCurve: null, average: 0 })), "0 é menor que 0,01 (faixa D): sem curva.");
});

test("inputProblem: confere período, data final e faixas", () => {
  assert.equal(inputProblem(input({}), "2026-12-06"), null);
  assert.match(inputProblem(input({ periodDays: "6" }), "2026-12-06"), /7 a 730/);
  assert.match(inputProblem(input({ periodDays: "abc" }), "2026-12-06"), /7 a 730/);
  assert.match(inputProblem(input({ endOn: "2026-12-07" }), "2026-12-06"), /ontem/);
  assert.match(inputProblem(input({ endOn: "" }), "2026-12-06"), /ontem/);
  assert.match(inputProblem(input({ cMin: "" }), "2026-12-06"), /quatro faixas/);
  assert.match(inputProblem(input({ bMin: "12" }), "2026-12-06"), /diminuir/);
  assert.match(inputProblem(input({ dMin: "0" }), "2026-12-06"), /diminuir/);
});
