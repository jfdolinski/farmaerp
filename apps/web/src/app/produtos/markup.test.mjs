// Contas de margem e markup. Roda com `npm test -w apps/web`.
import assert from "node:assert/strict";
import { test } from "node:test";
import { marginFromMarkup, markupFromMargin, markupFromPrice, priceFromMarkup } from "./markup.ts";

test("margem e markup são a mesma conta", () => {
  assert.equal(markupFromMargin(50), 100);
  assert.equal(markupFromMargin(20), 25);
  assert.equal(marginFromMarkup(100), 50);
  assert.equal(marginFromMarkup(25), 20);
  assert.equal(markupFromMargin(100), null);
  assert.equal(marginFromMarkup(-1), null);
});

test("preço pelo markup e markup pelo preço", () => {
  assert.equal(priceFromMarkup(10, 50), 15);
  assert.equal(priceFromMarkup(12.34, 30), 16.04);
  assert.equal(markupFromPrice(10, 15), 50);
  assert.equal(markupFromPrice(8, 10), 25);
});
