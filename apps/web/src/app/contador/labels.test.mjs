import assert from "node:assert/strict";
import { test } from "node:test";
import { dispatchStatus, documentText, monthOptions, monthText, parseEmails, phoneText } from "./labels.ts";

test("meses para enviar: o corrente e os 12 anteriores, com a virada do ano", () => {
  const months = monthOptions("2027-02-10");
  assert.equal(months.length, 13);
  assert.deepEqual(months.slice(0, 4), ["2027-02", "2027-01", "2026-12", "2026-11"]);
  assert.equal(months[12], "2026-02");
  assert.equal(monthText("2026-11"), "novembro de 2026");
  assert.equal(monthText("2026-11-01"), "novembro de 2026");
});

test("e-mails digitados: separa, põe em minúsculas e não repete", () => {
  assert.deepEqual(parseEmails(" Fiscal@Contabil.com.br\nsocio@contabil.com.br; fiscal@contabil.com.br ,\n\n"), ["fiscal@contabil.com.br", "socio@contabil.com.br"]);
  assert.deepEqual(parseEmails("  "), []);
});

test("documento e telefone com a pontuação", () => {
  assert.equal(documentText("11222333000181"), "11.222.333/0001-81");
  assert.equal(documentText("52998224725"), "529.982.247-25");
  assert.equal(documentText(null), "");
  assert.equal(phoneText("41999990000"), "(41) 99999-0000");
  assert.equal(phoneText("4133334444"), "(41) 3333-4444");
});

test("situação do envio", () => {
  const base = { status: "preparing", export_status: "queued", parts: 0, parts_sent: 0, last_error: null, attempts: 0 };
  assert.equal(dispatchStatus(base), "Montando o arquivo");
  assert.equal(dispatchStatus({ ...base, export_status: "done", parts: 2 }), "Na fila de envio");
  assert.equal(dispatchStatus({ ...base, status: "sending", parts: 3, parts_sent: 1 }), "Enviando (parte 2 de 3)");
  assert.equal(dispatchStatus({ ...base, status: "sent", parts: 3, parts_sent: 3 }), "Enviado em 3 e-mails");
  assert.equal(dispatchStatus({ ...base, status: "sent", parts: 1, parts_sent: 1 }), "Enviado");
  assert.equal(dispatchStatus({ ...base, status: "empty" }), "Nada a enviar: nenhum documento no mês");
  assert.equal(dispatchStatus({ ...base, status: "failed", last_error: "Falha no envio" }), "Falhou: Falha no envio");
  assert.equal(dispatchStatus({ ...base, export_status: "done", last_error: "Falha no envio", attempts: 1 }), "Nova tentativa em breve (1 de 3): Falha no envio");
});
