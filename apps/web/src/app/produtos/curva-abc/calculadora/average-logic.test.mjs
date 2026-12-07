import assert from "node:assert/strict";
import { test } from "node:test";
import { averageInputProblem, averageSteps, changeText, cutText } from "./average-logic.ts";

const product = (extra) => ({
  id: "p", code: 1, name: "Produto", quantity: 10035, salesCount: 11, typical: 4.5, limit: 13.5, atypicalSales: 1, atypicalQuantity: 10000,
  zeroDays: 0, zeroCalendarDays: 0, averageToday: 10035, averageClean: 35, averageAvailable: 35, ...extra,
});
const input = (extra) => ({
  periodDays: "120", endOn: "2026-12-06", calendar: {}, sensitivity: "3", floor: "10", minSales: "5", search: "", onlyAffected: false, ...extra,
});

test("averageInputProblem: confere período, data e os três parâmetros do corte", () => {
  assert.equal(averageInputProblem(input({}), "2026-12-06"), null);
  assert.equal(averageInputProblem(input({ sensitivity: "2,5" }), "2026-12-06"), null);
  assert.match(averageInputProblem(input({ periodDays: "3" }), "2026-12-06"), /7 a 730/);
  assert.match(averageInputProblem(input({ endOn: "2026-12-07" }), "2026-12-06"), /ontem/);
  assert.match(averageInputProblem(input({ sensitivity: "1" }), "2026-12-06"), /sensibilidade/);
  assert.match(averageInputProblem(input({ sensitivity: "3,25" }), "2026-12-06"), /sensibilidade/);
  assert.match(averageInputProblem(input({ floor: "0" }), "2026-12-06"), /piso/);
  assert.match(averageInputProblem(input({ floor: "2,5" }), "2026-12-06"), /piso/);
  assert.match(averageInputProblem(input({ minSales: "2" }), "2026-12-06"), /3 a 100/);
});

test("changeText: variação em relação à média de hoje", () => {
  assert.equal(changeText(10035, 35), "-99,7%");
  assert.equal(changeText(12, 17.1429), "+42,9%");
  assert.equal(changeText(5, 5), "igual");
  assert.equal(changeText(0, 3), "—");
});

test("cutText: explica o corte, a falta de corte e as poucas vendas", () => {
  assert.equal(cutText(product({}), 5), "O padrão é de até 4,5 un por venda; o limite ficou em 13,5 un. 1 venda passou do limite, somando 10.000 un.");
  assert.equal(cutText(product({ atypicalSales: 0, atypicalQuantity: 0 }), 5), "O padrão é de até 4,5 un por venda; o limite ficou em 13,5 un. Nenhuma das 11 vendas passou do limite.");
  assert.equal(cutText(product({ atypicalSales: 2, atypicalQuantity: 700 }), 5).endsWith("2 vendas passaram do limite, somando 700 un."), true);
  assert.equal(cutText(product({ salesCount: 3 }), 5), "Teve 3 vendas no período: com menos de 5, não há corte.");
  assert.equal(cutText(product({ salesCount: 1 }), 5), "Teve 1 venda no período: com menos de 5, não há corte.");
});

test("averageSteps: as três contas por extenso", () => {
  const steps = averageSteps(product({}), 30);
  assert.deepEqual(steps.map((step) => step.formula), [
    "10.035 ÷ 30 × 30 = 10.035",
    "(10.035 − 10.000) ÷ 30 × 30 = 35",
    "35 ÷ (30 − 0) × 30 = 35",
  ]);
  const stock = averageSteps(product({ quantity: 12, atypicalQuantity: 0, zeroDays: 9, averageToday: 12, averageClean: 12, averageAvailable: 17.1429 }), 30);
  assert.equal(stock[2].formula, "12 ÷ (30 − 9) × 30 = 17,1429");
  const empty = averageSteps(product({ quantity: 4, atypicalQuantity: 0, zeroDays: 30, averageAvailable: 0 }), 30);
  assert.match(empty[2].formula, /todos os dias úteis/);
});
