import assert from "node:assert/strict";
import { test } from "node:test";
import { couponPeriod, couponProblem, couponRule, couponValue, redeemedText, reportPeriod } from "./coupons.ts";

const plain = (text) => text.replaceAll("\u00a0", " ");
const draft = (change) => ({
  origin: "period", name: "Volte sempre", kind: "amount", value: 15, minTotal: 60, validFrom: "2026-12-29", validTo: "",
  periodTotal: 300, periodDays: 30, validityDays: 30, code: "", partnerName: "", commission: null, ...change,
});

test("compras por período: cobra o valor, o período e a validade do papel", () => {
  assert.equal(couponProblem(draft({})), null);
  assert.match(couponProblem(draft({ name: " " })), /nome/);
  assert.match(couponProblem(draft({ name: "Vinte letras no nome" })), /19 letras/);
  assert.match(couponProblem(draft({ value: null })), /valor do desconto/);
  assert.match(couponProblem(draft({ minTotal: 15 })), /maior que o valor/);
  assert.match(couponProblem(draft({ kind: "percent", value: 100 })), /menor que 100/);
  assert.equal(couponProblem(draft({ kind: "percent", value: 10, minTotal: null })), null);
  assert.match(couponProblem(draft({ periodTotal: 0 })), /somar em compras/);
  assert.match(couponProblem(draft({ periodDays: 366 })), /período/);
  assert.match(couponProblem(draft({ validityDays: 1.5 })), /validade/);
  assert.match(couponProblem(draft({ validTo: "2026-12-01" })), /antes do início/);
});

test("divulgador e código livre: cobram o código, e o divulgador também a comissão", () => {
  const partner = { origin: "partner", code: "ana10", partnerName: "Ana Exemplo", commission: 5 };
  assert.equal(couponProblem(draft(partner)), null);
  assert.match(couponProblem(draft({ ...partner, code: "ana 10" })), /3 a 20/);
  assert.match(couponProblem(draft({ ...partner, code: "k1234567890" })), /cupons impressos/);
  assert.match(couponProblem(draft({ ...partner, partnerName: "" })), /divulgador/);
  assert.match(couponProblem(draft({ ...partner, commission: null })), /comissão/);
  assert.equal(couponProblem(draft({ origin: "code", code: "NATAL" })), null);
});

test("textos da lista e do desempenho", () => {
  const row = {
    origin: "period", period_total: 300, period_days: 30, validity_days: 30, valid_from: "2026-12-29", valid_to: null,
    issued: 300, redeemed: 72, code: null, partner_name: null, once_per_customer: false,
  };
  assert.equal(plain(couponRule(row)), "R$ 300,00 em compras em 30 dias");
  assert.equal(couponPeriod(row), "Desde 29/12/2026; o papel vale 30 dias");
  assert.equal(redeemedText(row), "72 (24%)");
  const partner = { ...row, origin: "partner", code: "ANA10", partner_name: "Ana Exemplo", once_per_customer: true, validity_days: null, valid_to: "2027-01-31" };
  assert.equal(couponRule(partner), "Ana Exemplo, código ANA10, um uso por cliente");
  assert.equal(couponPeriod(partner), "29/12/2026 a 31/01/2027");
  assert.equal(redeemedText(partner), "—");
  assert.equal(couponValue("percent", 7.5), "7,5%");
  assert.equal(plain(couponValue("amount", 15)), "R$ 15,00");
});

test("período da apuração: o do endereço quando vale, senão os últimos 30 dias em Brasília", () => {
  const now = new Date("2026-12-30T01:00:00Z");
  assert.deepEqual(reportPeriod("2026-12-01", "2026-12-10", now), { from: "2026-12-01", to: "2026-12-10" });
  assert.deepEqual(reportPeriod("", "", now), { from: "2026-11-30", to: "2026-12-29" });
  assert.deepEqual(reportPeriod("2026-12-10", "2026-12-01", now), { from: "2026-11-30", to: "2026-12-29" });
  assert.deepEqual(reportPeriod("2024-01-01", "2026-12-01", now), { from: "2026-11-30", to: "2026-12-29" });
});
