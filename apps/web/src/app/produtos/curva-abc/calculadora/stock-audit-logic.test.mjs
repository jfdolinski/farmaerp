import assert from "node:assert/strict";
import { test } from "node:test";
import { AUDIT_TYPES, auditOrigin, auditValue, dailyAverage, FIELD_LABELS, stockDays } from "./stock-audit-logic.ts";

test("média diária: a limpa vence; sem ela, a da curva; sem as duas, nada", () => {
  assert.deepEqual(dailyAverage("90.0000", "120"), { value: 3, fromCurve: false });
  assert.deepEqual(dailyAverage("0", "120"), { value: 0, fromCurve: false });
  assert.deepEqual(dailyAverage(null, "60"), { value: 2, fromCurve: true });
  assert.equal(dailyAverage(null, null), null);
  assert.equal(dailyAverage(null, undefined), null);
});

test("dias de estoque: negativo vale zero e sem média não há conta", () => {
  assert.equal(stockDays(12, 3), 4);
  assert.equal(stockDays(-5, 3), 0);
  assert.equal(stockDays(10, 0), null);
  assert.equal(stockDays(10, undefined), null);
});

test("auditoria: valores e origem em palavras", () => {
  assert.equal(auditValue("average", 1.27), "1,27");
  assert.equal(auditValue("minimum", 1500), "1.500");
  assert.equal(auditValue("minimum", null), "—");
  assert.equal(auditValue("facing", 0), "0");
  assert.equal(auditValue("facing_until", "2030-01-31"), "31/01/2030");
  assert.equal(auditValue("facing_until", null), "Sem prazo");
  assert.equal(auditValue("curve", null), "Sem curva");
  assert.equal(auditValue("curve", "A"), "A");
  assert.equal(auditValue("lock", false), "Calculado");
  assert.equal(auditOrigin({ reason: "routine", author: null }), "Rotina");
  assert.equal(auditOrigin({ reason: "curve", author: "MARIA" }), "Recalculado na tela");
  assert.equal(auditOrigin({ reason: "shelf", author: "MARIA" }), "Digitado na tela");
  for (const type of Object.keys(AUDIT_TYPES)) assert.ok(FIELD_LABELS[type]);
});
