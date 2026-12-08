import assert from "node:assert/strict";
import { test } from "node:test";
import { canDiscard, discardTitle } from "./entry-discard.ts";

test("só nota em revisão ou que não é compra sai da tela", () => {
  assert.equal(canDiscard({ status: "review" }), true);
  assert.equal(canDiscard({ status: "not_postable" }), true);
  assert.equal(canDiscard({ status: "posted" }), false);
  assert.equal(canDiscard({ status: "cancelled" }), false);
});

test("título da confirmação", () => {
  assert.equal(discardTitle({ number: 123, supplier_name: "Distribuidora X" }), "Nota 123 de Distribuidora X");
});
