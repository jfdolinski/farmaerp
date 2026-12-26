import assert from "node:assert/strict";
import { test } from "node:test";
import { actionText, secondsText, timedOut } from "./labels.ts";

test("tempo em segundos com uma casa; a partir de um minuto, minutos e segundos", () => {
  assert.equal(secondsText(1234), "1,2 s");
  assert.equal(secondsText(9960), "10,0 s");
  assert.equal(secondsText(65_400), "1 min 05 s");
  assert.equal(secondsText(120_000), "2 min 00 s");
});

test("o método vira o que a rota faz", () => {
  assert.equal(actionText("GET"), "Consulta");
  assert.equal(actionText("POST"), "Gravação");
  assert.equal(actionText("OPTIONS"), "OPTIONS");
});

test("conta as rotas que passaram do corte de 10 s da retaguarda", () => {
  assert.equal(timedOut([{ max_ms: 9999 }, { max_ms: 10_000 }, { max_ms: 45_000 }]), 2);
});
