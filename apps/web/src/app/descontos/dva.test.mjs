import assert from "node:assert/strict";
import { test } from "node:test";
import { budgetProblem, competitorProblem, dvaMonth, monthText, remainingNote } from "./dva.ts";

test("mês: o do endereço quando vale, senão o de hoje", () => {
  assert.equal(dvaMonth("2026-12", "2027-01-01"), "2026-12");
  for (const wrong of ["", "2026-13", "12/2026", "2026-1"]) assert.equal(dvaMonth(wrong, "2027-01-01"), "2027-01");
  assert.equal(monthText("2027-01"), "01/2027");
});

test("saldo: sem verba, desligado, esgotado e passou", () => {
  const row = (amount, remaining) => remainingNote({ amount, remaining });
  assert.equal(row(null, null), "Sem verba definida");
  assert.equal(row(0, 0), "DVA desligado");
  assert.match(row(100, 0), /esgotada/);
  assert.match(row(100, -5), /Passou/);
  assert.equal(row(100, 40), null);
});

test("verba: cobra a loja e o valor; o máximo por venda é opcional", () => {
  assert.match(budgetProblem([], 100, "", null), /loja/);
  assert.match(budgetProblem(["a"], null, "", null), /verba/);
  assert.equal(budgetProblem(["a"], 0, "", null), null);
  assert.equal(budgetProblem(["a"], 100, "20,00", 20), null);
  assert.match(budgetProblem(["a"], 100, "0", 0), /maior que zero/);
  assert.match(budgetProblem(["a"], 100, "abc", null), /maior que zero/);
  assert.match(budgetProblem(["a"], 100, "200", 200), /não pode passar/);
});

test("concorrente: loja e nome", () => {
  assert.match(competitorProblem([], "Rede"), /loja/);
  assert.match(competitorProblem(["a"], " x "), /2 a 60/);
  assert.equal(competitorProblem(["a"], "Rede do Centro"), null);
});
