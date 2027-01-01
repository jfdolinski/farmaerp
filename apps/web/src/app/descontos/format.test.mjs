import assert from "node:assert/strict";
import { test } from "node:test";
import {
  draftFields, draftFinalText, draftProblem, EMPTY_DRAFT, endFilter, endingText, extendedDay, extensionProblem, lastValidDay,
  promotionDefaults, promotionFinalPrice, readDecimal,
} from "./format.ts";

test("prorrogar: dias a partir do fim de cada um (no vencido, de hoje) ou um dia só para todos", () => {
  const until10 = "2027-01-11T03:00:00+00:00";
  assert.equal(lastValidDay(until10), "2027-01-10");
  assert.equal(extendedDay(until10, { days: 7 }, "2027-01-08"), "2027-01-17");
  assert.equal(extendedDay(until10, { days: 30 }, "2027-01-10"), "2027-02-09");
  assert.equal(extendedDay(until10, { days: 7 }, "2027-01-20"), "2027-01-27");
  assert.equal(extendedDay(until10, { day: "2027-03-01" }, "2027-01-08"), "2027-03-01");
  assert.equal(extensionProblem(until10, "2027-01-11", "2027-01-08"), null);
  assert.ok(extensionProblem(until10, "2027-01-10", "2027-01-08"));
  assert.ok(extensionProblem(until10, "2027-01-15", "2027-01-20"));
  assert.equal(extensionProblem(until10, "2027-01-20", "2027-01-20"), null);
  assert.ok(extensionProblem(until10, "", "2027-01-08"));
});

test("o filtro pelo fim acha o desconto pelo último dia em que ele vale", () => {
  const { from, to } = endFilter("2027-01-10", "2027-01-10");
  const until = (day) => Date.parse(`${day}T03:00:00Z`); // 0h de Brasília do dia seguinte ao último
  assert.ok(until("2027-01-11") >= Date.parse(from) && until("2027-01-11") <= Date.parse(to));
  assert.ok(until("2027-01-10") < Date.parse(from));
  assert.ok(until("2027-01-12") > Date.parse(to));
  assert.deepEqual(endFilter("", ""), { from: "", to: "" });
});

test("aviso do login: hoje, amanhã ou o dia", () => {
  assert.equal(endingText("2027-01-31", "2027-01-31"), "termina hoje");
  assert.equal(endingText("2027-02-01", "2027-01-31"), "termina amanhã");
  assert.equal(endingText("2027-02-02", "2027-01-31"), "termina em 02/02/2027");
});

test("padrões do novo desconto por produto: exclusiva, rede inteira, de hoje ao fim do mês (Brasília)", () => {
  assert.deepEqual(promotionDefaults(new Date("2026-12-15T22:43:00Z")), {
    stacking: "exclusive", branchId: "", start: "2026-12-15", end: "2026-12-31", reason: "",
  });
  // 01h UTC de 1º de março ainda é 28 de fevereiro em Brasília.
  assert.deepEqual(promotionDefaults(new Date("2027-03-01T01:00:00Z")).start, "2027-02-28");
  assert.deepEqual(promotionDefaults(new Date("2027-03-01T01:00:00Z")).end, "2027-02-28");
  assert.equal(promotionDefaults(new Date("2028-02-10T12:00:00Z")).end, "2028-02-29");
});

test("número com vírgula ou ponto; o resto não vale", () => {
  assert.equal(readDecimal("7,5"), 7.5);
  assert.equal(readDecimal("1.234,56"), 1234.56);
  assert.equal(readDecimal("10"), 10);
  assert.equal(readDecimal(" "), null);
  assert.equal(readDecimal("abc"), null);
  assert.equal(readDecimal("-3"), null);
});

test("preço final: percentual sobre o preço atual ou o preço promocional", () => {
  assert.equal(promotionFinalPrice(12.9, "percent", 15), 10.97);
  assert.equal(promotionFinalPrice(12.9, "price", 9.99), 9.99);
  assert.equal(promotionFinalPrice(null, "percent", 10), null);
  assert.equal(promotionFinalPrice(null, "price", 5), 5);
  assert.equal(promotionFinalPrice(10, "percent", 150), null);
  assert.equal(promotionFinalPrice(10, "percent", null), null);
});

const draft = (change) => ({ ...EMPTY_DRAFT, level: "product", start: "2026-12-28", end: "2026-12-31", ...change });

test("cada tipo de desconto cobra só os campos dele", () => {
  assert.equal(draftProblem(draft({ value: "10" })), null);
  assert.match(draftProblem(draft({})), /percentual/);
  assert.match(draftProblem(draft({ mode: "price" })), /preço promocional/);
  assert.match(draftProblem(draft({ value: "10", end: "" })), /precisa do fim/);
  assert.equal(draftProblem(draft({ kind: "product", value: "10", end: "" })), null);
  assert.equal(draftProblem(draft({ kind: "buy_x_pay_y", buy: "3", pay: "2" })), null);
  assert.match(draftProblem(draft({ kind: "buy_x_pay_y", buy: "3", pay: "3" })), /menos unidades/);
  assert.match(draftProblem(draft({ kind: "buy_x_pay_y", buy: "2,5", pay: "1" })), /leva/);
  assert.match(draftProblem(draft({ kind: "quantity", value: "10", from: "1" })), /unidade/);
  for (const kind of ["payment_method", "customer_group", "agreement", "cart_total", "coupon"])
    assert.notEqual(draftProblem(draft({ kind, value: "10" })), null);
  assert.match(draftProblem(draft({ value: "10", end: "2026-12-01" })), /antes do início/);
});

test("o envio leva só os campos do tipo, mesmo com sobras de outro tipo digitado antes", () => {
  const full = { value: "10", buy: "3", pay: "2", from: "2", method: "pix", coupon: "ABC", minTotal: "50" };
  const sent = (kind) => Object.fromEntries(Object.entries(draftFields(draft({ ...full, kind }))).filter(([, v]) => v !== null));
  assert.deepEqual(sent("buy_x_pay_y"), { buyQuantity: 3, payQuantity: 2 });
  assert.deepEqual(sent("quantity"), { percent: 10, minQuantity: 2 });
  assert.deepEqual(sent("cart_total"), { percent: 10, minTotal: 50 });
  assert.deepEqual(sent("birthday"), { percent: 10 });
});

test("preço final conforme o tipo", () => {
  const plain = (text) => text?.replaceAll("\u00a0", " ");
  assert.equal(plain(draftFinalText(draft({ value: "10" }), 4)), "R$ 3,60");
  assert.equal(plain(draftFinalText(draft({ kind: "buy_x_pay_y", buy: "3", pay: "2" }), 4)), "3 por R$ 8,00");
  assert.equal(plain(draftFinalText(draft({ kind: "quantity", value: "10", from: "2" }), 4)), "R$ 3,60 a partir da 2ª");
  assert.equal(draftFinalText(draft({ kind: "buy_x_pay_y", buy: "3", pay: "2" }), null), null);
});
