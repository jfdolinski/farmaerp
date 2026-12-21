import assert from "node:assert/strict";
import { test } from "node:test";
import { FISCAL_FILTERS, FISCAL_LABELS } from "./labels.ts";
import { resendSummary } from "./resend-logic.ts";

const row = (id, code) => ({ id, code: `V${id}`, error: code ? { code, message: `Mensagem ${code}.` } : null });

test("resumo separa os pedidos, os que não precisavam e as falhas", () => {
  const mixed = resendSummary([row(1), row(2), row(3, "FA696"), row(4, "FA697"), row(5, "FA002")]);
  assert.equal(mixed.text, "2 pedidos feitos ao caixa, 2 não precisavam, 1 falhou.");
  assert.deepEqual(mixed.refused.map((r) => r.id), [3, 4, 5]);
  assert.deepEqual(resendSummary([row(1)]), { text: "1 pedido feito ao caixa.", refused: [] });
  assert.equal(resendSummary([row(1, "FA697")]).text, "0 pedidos feitos ao caixa, 1 não precisava.");
});

test("o filtro tem cada situação da nota e a que junta as sem autorização", () => {
  assert.deepEqual(Object.keys(FISCAL_FILTERS).sort(), [...Object.keys(FISCAL_LABELS), "unauthorized"].sort());
});
