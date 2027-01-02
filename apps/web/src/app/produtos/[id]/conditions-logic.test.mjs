import assert from "node:assert/strict";
import { test } from "node:test";
import { conditionCount, conditionFilter, endedText, periodText, ruleText } from "./conditions-logic.ts";

test("abre em vigor; filtro desconhecido também", () => {
  assert.equal(conditionFilter(undefined).status, "active");
  assert.equal(conditionFilter("qualquer").status, "active");
  assert.equal(conditionFilter("vencidas").status, "expired");
  assert.equal(conditionFilter("canceladas").status, "ended");
  assert.equal(conditionFilter("todas").status, "all");
});

test("quantidade de cada filtro e de todas", () => {
  const counts = { active: 2, expired: 5 };
  assert.equal(conditionCount(counts, "active"), 2);
  assert.equal(conditionCount(counts, "ended"), 0);
  assert.equal(conditionCount(counts, "all"), 7);
});

test("o período mostra o último dia em que vale, no horário de Brasília", () => {
  const starts_at = "2027-01-01T03:00:00+00:00";
  assert.equal(periodText({ starts_at, ends_at: "2027-01-11T03:00:00+00:00" }), "01/01/2027 até 10/01/2027");
  assert.equal(periodText({ starts_at, ends_at: "2027-01-11T02:59:59.999+00:00" }), "01/01/2027 até 10/01/2027");
  assert.equal(periodText({ starts_at, ends_at: null }), "Desde 01/01/2027, sem data final");
});

test("cancelada mostra quando e por quem", () => {
  assert.equal(endedText({ ended_at: "2027-01-02T01:00:00+00:00", ended_by: "ANA" }), "Cancelada em 01/01/2027 por ANA");
  assert.equal(endedText({ ended_at: "2027-01-02T15:00:00+00:00", ended_by: null }), "Cancelada em 02/01/2027");
  assert.equal(endedText({ ended_at: null, ended_by: null }), null);
});

test("cada regra em uma frase", () => {
  assert.equal(ruleText("max_discount", 12.5), "Desconto manual de até 12,5%");
  assert.equal(ruleText("cashback", 3), "3% de cashback para o cliente");
  assert.equal(ruleText("nova", 4), "4%");
});
