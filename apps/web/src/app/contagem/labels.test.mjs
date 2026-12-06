// Textos e contas da contagem por amostra. Roda com `npm test -w apps/web`.
import assert from "node:assert/strict";
import { test } from "node:test";
import { accuracyText, dayText, differenceText, reasonText, rulesFromForm, rulesText } from "./labels.ts";

test("o motivo de cada produto estar na contagem vira frase", () => {
  assert.equal(reasonText({ code: "subcategory", detail: "Shampoo" }), "Sorteado na categoria Shampoo");
  assert.equal(reasonText({ code: "no_sale", detail: "01/10/2026" }), "Sem venda desde 01/10/2026");
  assert.equal(reasonText({ code: "no_sale", detail: null }), "Tem saldo e nunca vendeu nesta filial");
  assert.equal(reasonText({ code: "canceled_sale", detail: "1-000041" }), "Venda cancelada 1-000041");
  assert.equal(reasonText({ code: "return", detail: "D1-000007" }), "Devolução D1-000007");
  assert.equal(reasonText({ code: "released_invoice", detail: "7001" }), "Nota de compra 7001 liberada pelo supervisor");
  assert.equal(reasonText({ code: "novo", detail: null }), "novo");
});

test("as regras do agendamento viram um resumo", () => {
  assert.equal(
    rulesText({
      subcategories: [{ categoryId: "a", quantity: 5, categoryName: "Shampoo" }],
      noSale: { days: 60, quantity: 10 },
      canceledSales: true,
      returns: true,
      releasedInvoices: false,
      periodDays: 7,
    }),
    "5 de Shampoo · 10 sem venda há 60 dias · vendas canceladas, devoluções dos últimos 7 dias",
  );
  assert.equal(
    rulesText({ subcategories: [], noSale: null, canceledSales: false, returns: false, releasedInvoices: true, periodDays: 3 }),
    "notas liberadas pelo supervisor dos últimos 3 dias",
  );
});

test("acuracidade, diferença e dia", () => {
  assert.equal(accuracyText(0, 0), "—");
  assert.equal(accuracyText(4, 7), "57,1%");
  assert.equal(accuracyText(7, 7), "100%");
  assert.equal(differenceText(null), "—");
  assert.equal(differenceText(0), "0");
  assert.equal(differenceText(2.5), "+2,5");
  assert.equal(differenceText(-3), "−3");
  assert.equal(dayText("2026-12-06"), "06/12/2026");
  assert.equal(dayText(null), "—");
});

test("o formulário vira as regras que a API espera", () => {
  const form = {
    categoryQuantity0: "5", categoryQuantity1: "", noSale: "on", noSaleDays: "60", noSaleQuantity: "10",
    returns: "on", periodDays: "",
  };
  assert.deepEqual(rulesFromForm((field) => form[field] ?? "", ["cat-1", ""]), {
    subcategories: [{ categoryId: "cat-1", quantity: 5 }],
    noSale: { days: 60, quantity: 10 },
    canceledSales: false,
    returns: true,
    releasedInvoices: false,
    periodDays: 7,
  });
  assert.equal(rulesFromForm(() => "", []).noSale, null);
});
