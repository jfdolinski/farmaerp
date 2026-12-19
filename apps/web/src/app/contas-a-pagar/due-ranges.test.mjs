import assert from "node:assert/strict";
import { test } from "node:test";
import { amountText, dueRange, isDueFilter, todayInBrazil } from "./due-ranges.ts";

test("hoje e amanhã", () => {
  assert.deepEqual(dueRange("2026-12-19", "hoje"), { from: "2026-12-19", to: "2026-12-19" });
  assert.deepEqual(dueRange("2026-12-31", "amanha"), { from: "2027-01-01", to: "2027-01-01" });
});

test("a semana vai de segunda a domingo", () => {
  // 19/12/2026 é sábado.
  assert.deepEqual(dueRange("2026-12-19", "semana"), { from: "2026-12-14", to: "2026-12-20" });
  assert.deepEqual(dueRange("2026-12-19", "proxima-semana"), { from: "2026-12-21", to: "2026-12-27" });
  // Segunda e domingo ficam na própria semana.
  assert.deepEqual(dueRange("2026-12-14", "semana"), { from: "2026-12-14", to: "2026-12-20" });
  assert.deepEqual(dueRange("2026-12-20", "semana"), { from: "2026-12-14", to: "2026-12-20" });
});

test("este mês e o próximo, virando o ano e com fevereiro", () => {
  assert.deepEqual(dueRange("2026-12-19", "mes"), { from: "2026-12-01", to: "2026-12-31" });
  assert.deepEqual(dueRange("2026-12-19", "proximo-mes"), { from: "2027-01-01", to: "2027-01-31" });
  assert.deepEqual(dueRange("2027-01-31", "proximo-mes"), { from: "2027-02-01", to: "2027-02-28" });
});

test("só os filtros conhecidos valem", () => {
  assert.equal(isDueFilter("semana"), true);
  assert.equal(isDueFilter("ano"), false);
});

test("hoje é o dia de Brasília, não o de Londres", () => {
  assert.equal(todayInBrazil(new Date("2026-12-20T01:30:00Z")), "2026-12-19");
  assert.equal(todayInBrazil(new Date("2026-12-20T03:30:00Z")), "2026-12-20");
});

test("valor digitado vira o texto da API", () => {
  assert.equal(amountText("1.234,56"), "1234.56");
  assert.equal(amountText("1234.56"), "1234.56");
  assert.equal(amountText(" R$ 10,5 "), "10.5");
  assert.equal(amountText(""), "0");
  assert.equal(amountText("abc"), "abc");
});
