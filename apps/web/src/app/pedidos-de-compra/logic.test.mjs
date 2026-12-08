import assert from "node:assert/strict";
import { test } from "node:test";
import { actionsFor, actionWarning, draftItems, draftTotal, eventText, itemRemark, orderCsv, orderFileName, packText, parseQuantity } from "./logic.ts";

const item = (over = {}) => ({
  productId: "p1", code: 10, name: "Dipirona 500mg", barcode: "7891", supplierCode: "F-1", quantity: 20, received: 0, pending: 20,
  pack: 10, unitCost: 10.5, total: 210, stock: 3, customerOrder: 0, noted: false, ...over,
});

test("cada situação oferece só as ações que o banco aceita", () => {
  assert.deepEqual(actionsFor("draft"), ["send", "cancel"]);
  assert.deepEqual(actionsFor("sent"), ["reopen", "close", "cancel"]);
  assert.deepEqual(actionsFor("partial"), ["close"]);
  for (const status of ["received", "closed", "cancelled"]) assert.deepEqual(actionsFor(status), []);
});

test("o aviso de encerrar conta os produtos que não chegaram", () => {
  const order = { status: "partial", items: [item({ pending: 0 }), item({ pending: 4 }), item({ pending: 1 })] };
  assert.match(actionWarning("close", order), /^2 produtos ainda não chegaram/);
  assert.match(actionWarning("close", { status: "sent", items: [item()] }), /^1 produto ainda não chegou/);
  assert.match(actionWarning("send", order), /mercadoria a caminho/);
});

test("a quantidade aceita vírgula, até três casas e recusa zero", () => {
  assert.equal(parseQuantity("12"), 12);
  assert.equal(parseQuantity(" 1,5 "), 1.5);
  assert.equal(parseQuantity("0"), null);
  assert.equal(parseQuantity("1,2345"), null);
  assert.equal(parseQuantity("abc"), null);
  assert.equal(parseQuantity(""), null);
});

test("o rascunho só é gravado com todas as quantidades válidas", () => {
  const lines = [
    { productId: "p1", code: 1, name: "Um", quantity: "2", pack: 1, unitCost: 3.333 },
    { productId: "p2", code: 2, name: "Dois", quantity: "1,5", pack: 1, unitCost: null },
  ];
  assert.deepEqual(draftItems(lines), { items: [{ productId: "p1", quantity: 2 }, { productId: "p2", quantity: 1.5 }] });
  assert.equal(draftTotal(lines), 6.67);
  assert.match(draftItems([...lines, { productId: "p3", code: 3, name: "Três", quantity: "", pack: 1, unitCost: 1 }]).problem, /Três/);
  assert.deepEqual(draftItems([]), { items: [] });
});

test("o histórico fala a língua da loja", () => {
  assert.equal(eventText({ kind: "receipt", at: "", userName: null, invoiceNumber: 123 }), "Baixa pela nota nº 123");
  assert.match(eventText({ kind: "receipt_reversed", at: "", userName: null, invoiceNumber: 123 }), /nota nº 123 estornada ou cancelada/);
  assert.equal(eventText({ kind: "created", at: "", userName: "Ana", invoiceNumber: null }), "Pedido gravado como rascunho");
});

test("a planilha do pedido sai em caixas fechadas quando dá", () => {
  const csv = orderCsv({ number: 7, supplierName: "Distribuidora; Sul", items: [item({ customerOrder: 3 }), item({ code: 11, name: "Solto", pack: 1, quantity: 3, unitCost: null, total: null, supplierCode: null })] });
  const lines = csv.replace("﻿", "").trim().split("\r\n");
  assert.equal(lines.length, 3);
  assert.equal(lines[1], '7;"Distribuidora; Sul";10;F-1;7891;Dipirona 500mg;2;10;20;10,5;210;Encomenda de cliente');
  assert.equal(lines[2], '7;"Distribuidora; Sul";11;;7891;Solto;;1;3;;;');
  assert.equal(orderFileName({ number: 7, supplierName: "Distribuidora São João" }), "pedido-de-compra-7-distribuidora-sao-joao.csv");
  assert.equal(packText(20, 10), "2 cx de 10 (20 un)");
  assert.equal(packText(15, 10), "15 un (fora da caixa de 10)");
});

test("a observação do item avisa o comprador da encomenda e da anotação", () => {
  assert.equal(itemRemark({ customerOrder: 0, noted: false }), null);
  assert.equal(itemRemark({ customerOrder: 2, noted: false }), "Encomenda de cliente");
  assert.equal(itemRemark({ customerOrder: 2, noted: true }), "Encomenda de cliente e Anotado pela loja");
});
