// Formatação dos campos com decimal ao sair do campo. Roda com `npm test -w apps/web`.
import assert from "node:assert/strict";
import { test } from "node:test";
import { COORDINATE, COST, formatDecimalText, MONEY, PERCENT_4, QUANTITY, SIGNED_MONEY } from "./decimal-field.ts";

test("dinheiro: vírgula e duas casas, sem milhar", () => {
  assert.equal(formatDecimalText("10", MONEY), "10,00");
  assert.equal(formatDecimalText("10,5", MONEY), "10,50");
  assert.equal(formatDecimalText("10.5", MONEY), "10,50");
  assert.equal(formatDecimalText("1.234,5", MONEY), "1234,50");
  assert.equal(formatDecimalText(" 7 ", MONEY), "7,00");
  assert.equal(formatDecimalText(",5", MONEY), "0,50");
  assert.equal(formatDecimalText("5,", MONEY), "5,00");
  assert.equal(formatDecimalText("007,1", MONEY), "7,10");
  assert.equal(formatDecimalText("0", MONEY), "0,00");
});

test("vazio continua vazio; inválido e casas demais ficam como foram digitados", () => {
  assert.equal(formatDecimalText("", MONEY), "");
  assert.equal(formatDecimalText("   ", MONEY), "");
  assert.equal(formatDecimalText("abc", MONEY), "abc");
  assert.equal(formatDecimalText("R$ 10", MONEY), "R$ 10");
  assert.equal(formatDecimalText("10,555", MONEY), "10,555");
  assert.equal(formatDecimalText("1,2,3", MONEY), "1,2,3");
  assert.equal(formatDecimalText("1.2.3", MONEY), "1.2.3");
  assert.equal(formatDecimalText("12.34,5", MONEY), "12.34,5");
  assert.equal(formatDecimalText(",", MONEY), ",");
  assert.equal(formatDecimalText("-5", MONEY), "-5");
});

test("custo: 2 a 6 casas, igual ao que a tela mostra", () => {
  assert.equal(formatDecimalText("10", COST), "10,00");
  assert.equal(formatDecimalText("10,123", COST), "10,123");
  assert.equal(formatDecimalText("10.123456", COST), "10,123456");
  assert.equal(formatDecimalText("10,1234567", COST), "10,1234567");
});

test("percentual de até 4 casas", () => {
  assert.equal(formatDecimalText("3", PERCENT_4), "3,00");
  assert.equal(formatDecimalText("3,125", PERCENT_4), "3,125");
});

test("quantidade e fracionamento: só as casas digitadas, até 3", () => {
  assert.equal(formatDecimalText("2", QUANTITY), "2");
  assert.equal(formatDecimalText("2.5", QUANTITY), "2,5");
  assert.equal(formatDecimalText("1.000,250", QUANTITY), "1000,250");
  assert.equal(formatDecimalText("2,5555", QUANTITY), "2,5555");
});

test("diferença em dinheiro aceita o sinal", () => {
  assert.equal(formatDecimalText("-2,5", SIGNED_MONEY), "-2,50");
  assert.equal(formatDecimalText("0.1", SIGNED_MONEY), "0,10");
  assert.equal(formatDecimalText("-1,234", SIGNED_MONEY), "-1,234");
});

test("coordenada aceita o sinal", () => {
  assert.equal(formatDecimalText("-23.561414", COORDINATE), "-23,561414");
  assert.equal(formatDecimalText("-0", COORDINATE), "0");
  assert.equal(formatDecimalText("46,655881", COORDINATE), "46,655881");
});
