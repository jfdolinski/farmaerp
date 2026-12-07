import assert from "node:assert/strict";
import { test } from "node:test";
import { groupProblem, keyOf, volumesComparison, volumesDiffer } from "./checkin-group.ts";

const row = (overrides = {}) => ({
  id: "a", branch_id: "b1", emitter_cnpj: "11222333000181", number: 100, for_entry: true, pending_count: 0,
  confirmation: "confirmed", confirmation_required: false, cancelled_at: null, checkin_status: null, ...overrides,
});

test("keyOf: tira espaços e pontos da chave lida", () => {
  assert.equal(keyOf(" 3526 1111.2223 ab "), "352611112223AB");
});

test("groupProblem: nota pronta entra; a primeira define fornecedor e filial", () => {
  assert.equal(groupProblem([], row()), null);
  assert.equal(groupProblem([row()], row({ id: "b", number: 101 })), null);
  assert.match(groupProblem([row()], row()), /já está no grupo/);
  assert.match(groupProblem([row()], row({ id: "b", emitter_cnpj: "99888777000166" })), /outro fornecedor/);
  assert.match(groupProblem([row()], row({ id: "b", branch_id: "b2" })), /outra filial/);
});

test("groupProblem: nota com produto sem ligação, conferida, cancelada ou sem Sefaz não entra", () => {
  assert.match(groupProblem([], row({ pending_count: 1 })), /1 produto sem ligação/);
  assert.match(groupProblem([], row({ pending_count: 3 })), /3 produtos sem ligação/);
  assert.match(groupProblem([], row({ checkin_status: "done" })), /já foi conferida/);
  assert.equal(groupProblem([], row({ checkin_status: "divergent" })), null);
  assert.match(groupProblem([], row({ for_entry: false })), /não está mais em conferência/);
  assert.match(groupProblem([], row({ cancelled_at: "2026-12-01" })), /cancelada/);
  assert.equal(groupProblem([], row({ confirmation: "pending" })), null);
  assert.match(groupProblem([], row({ confirmation: "pending", confirmation_required: true })), /Sefaz/);
  assert.match(groupProblem([], row({ confirmation: "mismatch" })), /Sefaz/);
  const full = Array.from({ length: 30 }, (_, i) => row({ id: `n${i}` }));
  assert.match(groupProblem(full, row({ id: "extra" })), /até 30 notas/);
});

test("volumesComparison: confere, falta, sobra e notas sem o dado", () => {
  assert.equal(volumesComparison(10, { expected: 10, unknown: 0 }), "nas notas: 10 (confere)");
  assert.equal(volumesComparison(8, { expected: 10, unknown: 0 }), "nas notas: 10 (faltam 2)");
  assert.equal(volumesComparison(12, { expected: 10, unknown: 0 }), "nas notas: 10 (2 a mais)");
  assert.equal(volumesComparison(12, { expected: 10, unknown: 1 }), "nas notas: 10 + 1 nota sem volumes informados");
  assert.equal(volumesComparison(12, { expected: null, unknown: 2 }), "2 notas sem volumes informados");
  assert.equal(volumesComparison(12, null), "");
  assert.equal(volumesDiffer(8, { expected: 10, unknown: 0 }), true);
  assert.equal(volumesDiffer(10, { expected: 10, unknown: 0 }), false);
  assert.equal(volumesDiffer(8, { expected: 10, unknown: 1 }), false);
});
