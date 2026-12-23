import assert from "node:assert/strict";
import { test } from "node:test";
import { routineState } from "./labels.ts";

const row = (code, extra = {}) => ({ code, kind: "continuous", last_seen_at: null, last_run: null, silent: true, ...extra });

test("os avisos do celular desligados pedem atenção; as outras rotinas sem configuração, não", () => {
  assert.deepEqual(routineState(row("push")), { text: "Desligada: confira a chave do Firebase na API", attention: true });
  assert.deepEqual(routineState(row("pbm")), { text: "Ainda não rodou neste servidor", attention: false });
});

test("ligados, seguem a última rodada", () => {
  const on = { last_seen_at: "2026-12-22T22:00:00-03:00", silent: false };
  assert.deepEqual(routineState(row("push", on)), { text: "Funcionando", attention: false });
  assert.deepEqual(routineState(row("push", { ...on, last_run: { status: "failed" } })), { text: "Última rodada falhou", attention: true });
});
