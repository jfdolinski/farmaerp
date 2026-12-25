import assert from "node:assert/strict";
import { test } from "node:test";
import { amountIn, differenceText, historyText, isReturn, lineText, noteText, parseMoney, situationOf, sumTotals } from "./labels.ts";

const plain = (text) => text.replace(/\u00a0/g, " ");
const line = (method, amount, more = {}) => ({ source: "sale", payment_id: "p", method, amount, form_id: null, form_name: null, card_brand: null, ...more });
const entry = (kind, more = {}) => ({
  id: "x", kind, moved_at: "2026-12-25T12:00:00Z", total: 0, lines: [], sale_id: null, return_id: null, code: null, sale_total: null, canceled: false, on_delivery: null,
  return_total: null, return_destination: null, return_paid: false, reason: null, customer_name: null, person_name: null, released_by_name: null, ...more,
});

test("situação: aberto no PDV, em conferência até concluir, fechado depois", () => {
  assert.equal(situationOf({ status: "open", reviewed_at: null }), "open");
  assert.equal(situationOf({ status: "closed", reviewed_at: null }), "review");
  assert.equal(situationOf({ status: "closed", reviewed_at: "2026-12-25T12:00:00Z" }), "closed");
});

test("soma a venda na coluna de cada forma, sem erro de centavo; sem a forma, fica vazio", () => {
  const sale = entry("sale", { lines: [line("cash", 0.1), line("cash", 0.2), line("pix", 5)] });
  assert.equal(amountIn(sale, "cash"), 0.3);
  assert.equal(amountIn(sale, "pix"), 5);
  assert.equal(amountIn(sale, "agreement"), null);
  assert.equal(sumTotals({ cash: 0.1, pix: 0.2, return_credit: -0.3 }), 0);
});

test("só a devolução ao cliente fica em vermelho; a sangria não", () => {
  assert.deepEqual(["return", "return_document", "cancel_refund", "withdrawal", "sale"].map((kind) => isReturn({ kind })), [true, true, true, false, false]);
});

test("nome da forma: a cadastrada, com a bandeira só quando falta", () => {
  assert.equal(lineText(line("credit_card", 1)), "Cartão de crédito");
  assert.equal(lineText(line("credit_card", 1, { card_brand: "VISA" })), "Cartão de crédito VISA");
  assert.equal(lineText(line("credit_card", 1, { form_name: "Crédito Visa", card_brand: "VISA" })), "Crédito Visa");
});

test("observação do movimento", () => {
  assert.equal(plain(noteText(entry("sale", { on_delivery: 23 }))), "R$ 23,00 a receber na entrega");
  assert.equal(plain(noteText(entry("return_document", { return_destination: "cash", return_total: 15, reason: "DESISTIU" }))), "R$ 15,00 ainda não pagos ao cliente · DESISTIU");
  assert.equal(noteText(entry("withdrawal", { reason: "COFRE", released_by_name: "Gerente" })), "COFRE · liberada por Gerente");
});

test("lê o valor digitado e recusa o que não é valor", () => {
  assert.deepEqual(["1.234,56", "1234.56", "0", " 10 ", "", "-1", "1,234", "abc"].map(parseMoney), [1234.56, 1234.56, 0, 10, null, null, null, null]);
});

test("diferença e histórico em palavras", () => {
  assert.equal(plain(differenceText(-5)), "Falta de R$ 5,00");
  assert.equal(differenceText(0), "Sem diferença");
  const event = (kind, detail = {}) => ({ id: "1", kind, at: "", user_name: "Ana", reason: null, detail });
  assert.equal(plain(historyText(event("payment_changed", { from: "cash", to: "pix", amount: 40, from_form: null, to_form: "PIX", reference: "1-000123", source: "sale" }))), "R$ 40,00 de Dinheiro para PIX (venda 1-000123)");
  assert.equal(plain(historyText(event("count_changed", { pix: { from: 1, to: 2 }, cash: { from: 45, to: 50 } }))), "Valor informado: Dinheiro de R$ 45,00 para R$ 50,00; PIX de R$ 1,00 para R$ 2,00");
});
