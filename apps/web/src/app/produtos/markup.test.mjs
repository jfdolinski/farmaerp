// Contas de margem e markup. Roda com `npm test -w apps/web`.
import assert from "node:assert/strict";
import { test } from "node:test";
import { marginFromMarkup, markupFromMargin, markupFromPrice, priceFromMarkup, shownMargin } from "./markup.ts";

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

test("margem mostrada: a gravada quando dá o preço; senão, a do preço", () => {
  assert.equal(shownMargin(0.1, 0.07, 33), 33);
  assert.equal(shownMargin(20, 10, 30), 50);
  assert.equal(shownMargin(20, 10, null), 50);
  assert.equal(shownMargin(5, 10, 0), -100);
  assert.equal(shownMargin(20, null, 30), 30);
  assert.equal(shownMargin(null, 10, 30), 30);
});
