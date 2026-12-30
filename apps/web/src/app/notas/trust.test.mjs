import assert from "node:assert/strict";
import { test } from "node:test";
import { trustPending, trustSummary } from "./trust.ts";

const trust = (overrides = {}) => ({
  trusted: false, required: 10, blocker: null, supplier: { clean: 10, reason: null }, products: 12, products_ok: 12, missing: [], ...overrides,
});

test("nota confiável não tem pendência", () => {
  assert.deepEqual(trustPending(trust({ trusted: true })), []);
});

test("diz o que falta no fornecedor e em cada produto", () => {
  const value = trust({
    supplier: { clean: 3, reason: "changed" },
    products_ok: 9,
    missing: [
      { item_number: 2, name: "DIPIRONA", clean: 7, reason: "few" },
      { item_number: 5, name: "SORO", clean: 0, reason: "unit" },
      { item_number: 8, name: "ITEM NOVO", clean: 0, reason: "unlinked" },
    ],
  });
  assert.equal(trustSummary(value), "Fornecedor: 3 de 10 · Produtos: 9 de 12");
  assert.deepEqual(trustPending(value), [
    "Fornecedor: 3 de 10 entradas (o fracionamento foi alterado)",
    "Item 2, DIPIRONA: 7 de 10 entradas",
    "Item 5, SORO: 0 de 10 entradas (a unidade da nota é diferente da usada antes)",
    "Item 8, ITEM NOVO: ainda sem produto ligado",
  ]);
});

test("a pendência da própria nota vem primeiro", () => {
  assert.deepEqual(trustPending(trust({ blocker: "cancelled" })), ["O emitente cancelou esta nota."]);
});
