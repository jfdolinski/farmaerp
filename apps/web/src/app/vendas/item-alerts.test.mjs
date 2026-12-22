import assert from "node:assert/strict";
import { test } from "node:test";
import { itemAlerts as withText } from "./item-alerts.ts";
import { alertText } from "./labels.ts";

const itemAlerts = (source) => withText(source, alertText);

const sale = (extra = {}) => ({
  items: [{ line: 1, product_code: 4102 }, { line: 2, product_code: 4934 }, { line: 3, product_code: 10 }],
  alerts: [],
  tax_problems: [],
  nfce: null,
  situation: "normal",
  nfce_pending: null,
  nfce_resend: null,
  ...extra,
});

test("alerta do item entra na linha dele; o da venda inteira não marca item", () => {
  const map = itemAlerts(sale({ alerts: [
    { kind: "negative_stock", line: 3, detail: { balance: -2 } },
    { kind: "credit_blocked", line: null, detail: {} },
  ] }));
  assert.deepEqual([...map.keys()], [3]);
  assert.match(map.get(3).problems[0], /Estoque ficou negativo: saldo -2/);
});

test("todos os itens sem tributação são marcados, não só o que o caixa citou", () => {
  const map = itemAlerts(sale({
    tax_problems: [{ line: 2, message: "O produto não tem NCM." }, { line: 3, message: null }],
    nfce_pending: { detail: "Produto 4934 sem tributação.", at: "2026-12-20T20:09:00Z" },
  }));
  assert.deepEqual([...map.keys()], [2, 3]);
  assert.deepEqual(map.get(2), { problems: ["Sem tributação para a nota. O produto não tem NCM."], fixed: false });
});

test("vale o motivo mais novo do caixa; produto já corrigido na central não fica vermelho", () => {
  const map = itemAlerts(sale({
    nfce_pending: { detail: "Produto 4102 sem tributação.", at: "2026-12-20T20:09:00Z" },
    nfce_resend: { last: { status: "failed", result_detail: "Produto 4934 sem tributação.", finished_at: "2026-12-22T15:29:00Z" } },
  }));
  assert.deepEqual([...map.entries()], [[2, { problems: [], fixed: true }]]);
});

test("tributação que a nota não atende marca o item citado pelo caixa", () => {
  const map = itemAlerts(sale({ nfce_pending: { detail: "CST 70 não atendido na NFC-e (item 10).", at: "2026-12-20T20:09:00Z" } }));
  assert.match(map.get(3).problems[0], /CST 70/);
});

test("com a nota emitida ou a venda cancelada, o motivo antigo não marca nada", () => {
  const old = { tax_problems: [{ line: 1, message: null }], nfce_pending: { detail: "Produto 4102 sem tributação.", at: "2026-12-20T20:09:00Z" } };
  assert.equal(itemAlerts(sale({ ...old, nfce: { id: "x" } })).size, 0);
  assert.equal(itemAlerts(sale({ ...old, situation: "canceled" })).size, 0);
});
