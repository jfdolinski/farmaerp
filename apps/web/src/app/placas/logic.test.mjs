import assert from "node:assert/strict";
import { test } from "node:test";
import { countBy, dateTimeText, formatNumbers, parseNumbers } from "./logic.ts";

test("lista da conferência: faixas, separadores e repetidos", () => {
  assert.deepEqual(parseNumbers("1-3, 5; 7 9\n5"), [1, 2, 3, 5, 7, 9]);
  assert.deepEqual(parseNumbers("1 a 3, 10 - 11"), [1, 2, 3, 10, 11]);
  assert.deepEqual(parseNumbers(" 32 "), [32]);
  assert.equal(parseNumbers("9998-9999").length, 2);
});

test("lista que não dá para entender volta vazia", () => {
  for (const text of ["", "  ", "abc", "0", "5-3", "1-2-3", "10000", "1,x", "-3"]) assert.equal(parseNumbers(text), null, text);
});

test("números em texto curto", () => {
  assert.equal(formatNumbers([3, 1, 2, 7]), "1 a 3, 7");
  assert.equal(formatNumbers([1, 2, 5]), "1, 2, 5");
  assert.equal(formatNumbers([]), "");
});

test("contagem: as situações somam o total, e fora de uso junta danificada e desligada", () => {
  const count = countBy(["available", "available", "in_use", "not_returned", "lost", "damaged", "off"].map((state) => ({ state })));
  assert.deepEqual(count, { all: 7, available: 2, in_use: 1, not_returned: 1, lost: 1, out_of_use: 2 });
  const { all, ...rest } = count;
  assert.equal(Object.values(rest).reduce((sum, n) => sum + n, 0), all);
});

test("data no horário do Brasil", () => {
  assert.equal(dateTimeText("2026-12-23T22:20:00Z"), "23/12/2026, 19:20");
});
