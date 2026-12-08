import assert from "node:assert/strict";
import { test } from "node:test";
import { groupBySupplier, orderItems, packText, requestTags, requestText, quantityOf, quantityProblem, suggestionCsv, suggestionSteps } from "./logic.ts";

const product = (extra) => ({
  id: "p1", code: 10, name: "Dipirona", barcode: "789", curve: "A", supplierId: "s1", supplierName: "Distribuidora Um", supplierCode: "UM-1",
  stock: 10, incoming: 2, ordered: 0, drafted: 0, minimum: 15, maximum: 30, locked: false, baseNeeded: 18, requested: 0, customerOrders: 0, notes: 0, requests: [], needed: 18, pack: 10, packs: 2, suggested: 20, lastCost: 10.5,
  lastPurchaseAt: "2026-12-01T12:00:00Z", total: 210, surplus: [], ...extra,
});
const none = { quantities: {}, removed: {} };

test("quantityOf e quantityProblem: vale a digitada quando é um número; senão a sugerida", () => {
  assert.equal(quantityOf(product({}), none), 20);
  assert.equal(quantityOf(product({}), { quantities: { p1: "30" }, removed: {} }), 30);
  assert.equal(quantityOf(product({}), { quantities: { p1: " 2,5 " }, removed: {} }), 2.5);
  assert.equal(quantityOf(product({}), { quantities: { p1: "abc" }, removed: {} }), 20);
  assert.equal(quantityProblem("abc"), "Informe a quantidade em unidades, com até três casas.");
  assert.equal(quantityProblem("12,5"), null);
  assert.equal(quantityProblem(""), null);
  assert.equal(quantityProblem(undefined), null);
});

test("groupBySupplier: agrupa, soma com o ajuste e deixa sem fornecedor no fim", () => {
  const products = [
    product({ id: "p0", supplierId: null, supplierName: null, lastCost: null, total: null, suggested: 5, pack: 1 }),
    product({}),
    product({ id: "p2", suggested: 3, pack: 1, lastCost: 2 }),
    product({ id: "p3", supplierId: "s0", supplierName: "Atacado Alfa", suggested: 4, lastCost: 1.111 }),
  ];
  const groups = groupBySupplier(products, { quantities: { p1: "30" }, removed: { p2: true } });
  assert.deepEqual(groups.map((group) => group.name), ["Atacado Alfa", "Distribuidora Um", "Sem fornecedor"]);
  assert.deepEqual(groups[1].products.map((item) => item.id), ["p1"]);
  assert.equal(groups[1].total, 315);
  assert.equal(groups[1].units, 30);
  assert.equal(groups[0].total, 4.44);
  assert.equal(groups[2].withoutCost, 1);
  // Quantidade zero tira o produto.
  assert.equal(groupBySupplier([product({})], { quantities: { p1: "0" }, removed: {} }).length, 0);
});

test("packText e suggestionSteps: a embalagem e a conta por extenso", () => {
  assert.equal(packText(20, 10), "2 cx de 10 (20 un)");
  assert.equal(packText(5, 1), "5 un");
  assert.equal(packText(25, 10), "25 un (fora da caixa de 10)");
  const steps = suggestionSteps(product({}));
  assert.equal(steps[0].formula, "10 em estoque + 2 a caminho (nota em conferência) = 12");
  assert.match(steps[1].formula, /12 está no mínimo \(15\) ou abaixo dele$/);
  assert.equal(steps[2].formula, "30 − 12 = 18");
  assert.match(steps[3].formula, /18 ÷ 10 por caixa → 2 cx = 20 un/);
  assert.match(suggestionSteps(product({ locked: true }))[1].formula, /travados à mão/);
  assert.match(suggestionSteps(product({ pack: 1, suggested: 18 }))[3].formula, /Comprado por unidade: 18 un/);
});

test("suggestionCsv: planilha com ponto e vírgula, vírgula decimal e aspas quando precisa", () => {
  const products = [product({ name: 'Dipirona "500"; 20 cp' }), product({ id: "p0", supplierId: null, supplierName: null, supplierCode: null, lastCost: null, pack: 1, suggested: 5 })];
  const csv = suggestionCsv(groupBySupplier(products, none), none);
  const lines = csv.replace("﻿", "").trim().split("\r\n");
  assert.equal(lines.length, 3);
  assert.equal(lines[0].split(";")[0], "Fornecedor");
  assert.equal(lines[1], 'Distribuidora Um;10;UM-1;789;"Dipirona ""500""; 20 cp";2;10;20;10,5;210;');
  assert.equal(lines[2], "Sem fornecedor;10;;789;Dipirona;;1;5;;;");
  assert.ok(csv.startsWith("﻿"));
});

test("a conta diz de onde vem o a caminho, e o pedido leva as quantidades ajustadas", () => {
  const first = (extra) => suggestionSteps(product(extra))[0].formula;
  assert.match(first({}), /2 a caminho \(nota em conferência\)/);
  assert.match(first({ ordered: 2 }), /2 a caminho \(pedido enviado\)/);
  assert.match(first({ incoming: 5, ordered: 3 }), /5 a caminho \(3 de pedido enviado, o resto de nota em conferência\)/);
  assert.doesNotMatch(first({ incoming: 0 }), /\(/);
  const adjustments = { quantities: { p1: "30" }, removed: { p2: true } };
  const [group] = groupBySupplier([product({}), product({ id: "p2" }), product({ id: "p3" })], adjustments);
  assert.deepEqual(orderItems(group, adjustments), [{ productId: "p1", quantity: 30 }, { productId: "p3", quantity: 20 }]);
});

test("encomenda e anotação: selos, conta por extenso e observação na planilha", () => {
  const ordered = product({ minimum: null, maximum: null, stock: 0, incoming: 0, baseNeeded: 0, requested: 5, customerOrders: 2, needed: 5, pack: 1, packs: 5, suggested: 5 });
  assert.deepEqual(requestTags(ordered), ["Encomenda"]);
  assert.deepEqual(requestTags(product({ customerOrders: 1, notes: 2 })), ["Encomenda", "Anotado"]);
  assert.deepEqual(requestTags(product({})), []);
  const steps = suggestionSteps(ordered);
  assert.equal(steps[1].formula, "Sem mínimo e máximo gravados nesta filial: pela conta não compraria");
  assert.deepEqual(steps[2], { label: "2 encomendas de clientes", formula: "0 + 5 encomendado = 5" });
  assert.equal(steps[3].formula, "Comprado por unidade: 5 un");
  // Abaixo do mínimo e com encomenda: as duas contas somam.
  const both = suggestionSteps(product({ requested: 4, customerOrders: 1, needed: 22, packs: 3, suggested: 30 }));
  assert.equal(both[3].label, "Encomenda de cliente");
  assert.equal(both[3].formula, "18 + 4 encomendado = 22");
  // Acima do mínimo, só anotado.
  const noted = suggestionSteps(product({ stock: 40, incoming: 0, baseNeeded: 0, notes: 1, needed: 0, packs: 0, suggested: 0 }));
  assert.equal(noted[1].formula, "Pelo mínimo (15) e máximo (30) não compraria agora");
  assert.equal(noted.at(-1).label, "Anotado pela loja");
  assert.equal(requestText({ kind: "customer_order", quantity: 3, customerName: "Maria", note: "Retira sexta", requestedBy: "Ana", createdAt: "" }),
    'Encomenda de 3 un para Maria, lançada por Ana: "Retira sexta"');
  assert.equal(requestText({ kind: "customer_order", quantity: 1, customerName: null, note: null, requestedBy: null, createdAt: "" }), "Encomenda de 1 un para cliente");
  assert.equal(requestText({ kind: "note", quantity: null, customerName: null, note: null, requestedBy: "Ana", createdAt: "" }), "Anotação, lançada por Ana");
  const [group] = groupBySupplier([product({ customerOrders: 1, notes: 1 })], none);
  const lines = suggestionCsv([group], none).trim().split("\r\n");
  assert.ok(lines[0].endsWith(";Observação"));
  assert.ok(lines[1].endsWith(";Encomenda de cliente e Anotado pela loja"));
});
