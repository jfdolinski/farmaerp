import assert from "node:assert/strict";
import { test } from "node:test";
import { expenseDetail, nextMonth, pendingBranches, progress } from "./logic.ts";

const item = (type_name, status, extra = {}) => ({ type_id: type_name, type_name, status, cause: status === "missing" ? "never" : null, starts_on: null, ends_on: null, paid_by: null, reason: null, ...extra });
const branch = (name, expenses) => ({ id: name, name, company: "Empresa", created_on: "2026-12-01", expenses });

test("mês seguinte vira o ano", () => {
  assert.equal(nextMonth("2026-11"), "2026-12");
  assert.equal(nextMonth("2026-12"), "2027-01");
});

test("conta vigente, vencendo e dispensada como resolvidas", () => {
  const all = branch("Centro", [item("A", "current"), item("B", "ending"), item("C", "exempt"), item("D", "missing")]);
  assert.deepEqual(progress(all), { done: 3, total: 4, missing: 1, ending: 1 });
  assert.deepEqual(progress(branch("Nova", [])), { done: 0, total: 0, missing: 0, ending: 0 });
});

test("explica a situação de cada despesa", () => {
  assert.equal(expenseDetail(item("A", "missing")), "Nunca foi programada.");
  assert.equal(expenseDetail(item("A", "missing", { cause: "future", starts_on: "2027-02" })), "A programação só começa em 02/2027.");
  assert.equal(expenseDetail(item("A", "missing", { cause: "expired", ends_on: "2026-10" })), "A programação terminou em 10/2026.");
  assert.equal(expenseDetail(item("A", "missing", { cause: "inactive" })), "A programação está desativada.");
  assert.equal(expenseDetail(item("A", "ending", { ends_on: "2027-01", paid_by: "Matriz" })), "Paga por Matriz. Programada só até 01/2027.");
  assert.equal(expenseDetail(item("A", "exempt", { reason: "Imóvel próprio" })), "Motivo: Imóvel próprio");
});

test("o aviso traz só o que falta ou vence, com as que faltam primeiro", () => {
  const data = {
    month: "2026-12",
    branches: [
      branch("Bairro", [item("ÁGUA", "ending", { ends_on: "2026-12" }), item("LUZ", "current")]),
      branch("Centro", [item("LUZ", "current"), item("ALUGUEL", "exempt")]),
      branch("Sul", [item("ALUGUEL", "missing"), item("LUZ", "missing")]),
    ],
  };
  assert.deepEqual(pendingBranches(data), [
    { id: "Sul", name: "Sul", missing: ["ALUGUEL", "LUZ"], ending: [] },
    { id: "Bairro", name: "Bairro", missing: [], ending: [{ name: "ÁGUA", until: "12/2026" }] },
  ]);
  assert.deepEqual(pendingBranches({ month: "2026-12", branches: [] }), []);
});
