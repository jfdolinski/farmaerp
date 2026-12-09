import assert from "node:assert/strict";
import { test } from "node:test";
import { kindLabel, previewLines } from "./kinds.ts";

test("prévia em frases, só com o que muda", () => {
  const base = { kept: "Analgésicos", merged: [], products: 0, customers: 0, rules: 0, discounts: 0, children: 0 };
  assert.deepEqual(previewLines(base), []);
  assert.deepEqual(previewLines({ ...base, products: 1, rules: 2, children: 3 }), [
    "1 produto passa para Analgésicos.",
    "2 regras de preço são copiadas para Analgésicos.",
    "3 categorias filhas são juntadas às de mesmo nome (ou recriadas em Analgésicos).",
  ]);
  assert.equal(kindLabel("price_family"), "Famílias de preço");
  assert.equal(kindLabel("outro"), "outro");
});
