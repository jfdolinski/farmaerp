import assert from "node:assert/strict";
import { test } from "node:test";
import { checkTitles, daysText, feeText, optionText, parseDays, pickOption } from "./terms.ts";

const option = (days, more = {}) => ({ method: "boleto", days, discount_percent: 0, main: false, ...more });
const agreement = (options, bank_fee = null) => ({ options, bank_fee, branch_exception: false, issued_on: "2026-12-24" });

test("lê os prazos digitados e recusa fora de ordem, repetido, longo demais ou que não é número", () => {
  assert.deepEqual(parseDays("28/35/42"), [28, 35, 42]);
  assert.deepEqual(parseDays(" 28, 35 42 dias"), [28, 35, 42]);
  assert.deepEqual(parseDays("À vista"), [0]);
  assert.deepEqual(parseDays("0"), [0]);
  for (const bad of ["", "35/28", "28/28", "366", "x", "28.5", Array.from({ length: 25 }, (_, i) => i + 1).join("/")]) assert.equal(parseDays(bad), null, bad);
});

test("escreve a forma e a taxa", () => {
  assert.equal(daysText([0]), "à vista");
  assert.equal(optionText(option([28, 35], { discount_percent: 2.5 })), "Boleto 28/35 dias, desconto de 2,5%");
  assert.equal(feeText(null), "taxa não combinada");
  assert.equal(feeText(0), "sem taxa de boleto");
});

test("compara com a forma que serve e, sem nenhuma, com a principal", () => {
  const options = [option([15], { method: "pix" }), option([28, 35], { main: true })];
  assert.equal(pickOption(options, "2026-12-24", ["2027-01-08"]).method, "pix");
  assert.deepEqual(pickOption(options, "2026-12-24", ["2027-01-07"]).days, [28, 35]);
  assert.equal(pickOption([], "2026-12-24", ["2027-01-07"]), null);
});

test("aponta prazo menor (pela ordem do vencimento), taxa maior e número de parcelas", () => {
  const checked = checkTitles(agreement([option([28, 35], { main: true })], 3), [{ due: "2027-01-28", fee: 5 }, { due: "2027-01-10", fee: 3 }]);
  assert.deepEqual(checked.titles, [{ due: null, fee: 3 }, { due: "2027-01-21", fee: null }]);
  assert.equal(checked.count, null);
  assert.equal(checkTitles(agreement([option([28, 35], { main: true })]), [{ due: "2027-01-21", fee: 9 }]).count, 2);
  assert.deepEqual(checkTitles(agreement([], 0), [{ due: "2026-12-24", fee: 1 }]), { option: null, count: null, titles: [{ due: null, fee: 0 }] });
});
