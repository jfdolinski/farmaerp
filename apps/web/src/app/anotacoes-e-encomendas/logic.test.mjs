import assert from "node:assert/strict";
import { test } from "node:test";
import { customerText, needsAttention, parseQuantity, requestBody, statusLabel } from "./logic.ts";

test("a situação fala a língua da loja e destaca a encomenda que chegou", () => {
  assert.equal(statusLabel({ kind: "note", status: "open" }), "Aguardando compra");
  assert.equal(statusLabel({ kind: "note", status: "arrived" }), "Chegou");
  assert.equal(statusLabel({ kind: "customer_order", status: "arrived" }), "Chegou: avisar o cliente");
  assert.equal(statusLabel({ kind: "customer_order", status: "ordered" }), "Pedido feito");
  assert.equal(needsAttention({ kind: "customer_order", status: "arrived" }), true);
  assert.equal(needsAttention({ kind: "note", status: "arrived" }), false);
  assert.equal(needsAttention({ kind: "customer_order", status: "delivered" }), false);
});

test("o cliente só aparece para quem pode ver", () => {
  assert.equal(customerText({ kind: "note", customerName: null, customerPhone: null }), "—");
  assert.equal(customerText({ kind: "customer_order", customerName: null, customerPhone: null }), "Cliente (sem permissão para ver)");
  assert.equal(customerText({ kind: "customer_order", customerName: "Maria", customerPhone: "11999990000" }), "Maria · 11999990000");
  assert.equal(customerText({ kind: "customer_order", customerName: "Maria", customerPhone: null }), "Maria");
});

test("o lançamento só sai completo", () => {
  const draft = { kind: "note", productId: null, customerId: null, quantity: "", note: "" };
  assert.match(requestBody(draft).problem, /produto/);
  assert.deepEqual(requestBody({ ...draft, productId: "p1", note: "  acabou  " }), { body: { kind: "note", productId: "p1", note: "acabou" } });
  assert.deepEqual(requestBody({ ...draft, productId: "p1" }), { body: { kind: "note", productId: "p1" } });
  assert.match(requestBody({ ...draft, productId: "p1", note: "x".repeat(301) }).problem, /300/);
  const order = { ...draft, kind: "customer_order", productId: "p1" };
  assert.match(requestBody(order).problem, /cliente/);
  assert.match(requestBody({ ...order, customerId: "c1", quantity: "0" }).problem, /quantidade/);
  assert.deepEqual(requestBody({ ...order, customerId: "c1", quantity: "2,5" }), { body: { kind: "customer_order", productId: "p1", customerId: "c1", quantity: 2.5 } });
  assert.equal(parseQuantity("1,2345"), null);
});
