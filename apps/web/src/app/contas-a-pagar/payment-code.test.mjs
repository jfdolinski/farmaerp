import assert from "node:assert/strict";
import { test } from "node:test";
import { codeText, usedText } from "./payment-code.ts";

const code = { barcode: "", line: "", kind: "boleto", bank: "341", amount: 1234.5, due_date: "2027-01-08", segment: null, company: null, used_by: null, suggestion: null };

test("o que veio no código e o que falta digitar", () => {
  assert.match(codeText(code), /^Boleto do banco Itaú: valor R\$\s1\.234,50, vencimento 08\/01\/2027\.$/);
  assert.equal(codeText({ ...code, bank: "999", amount: null, due_date: null }), "Boleto do banco 999. O código não traz valor nem vencimento: preencha à mão.");
  assert.match(codeText({ ...code, kind: "utility", bank: null, segment: "3", due_date: null }), /^Conta de energia ou gás: valor R\$\s1\.234,50\. O código não traz vencimento: preencha à mão\.$/);
});

test("boleto que já está em outro título", () => {
  assert.equal(usedText(code), null);
  assert.equal(usedText({ ...code, used_by: {} }), "Este boleto já está no contas a pagar de outra filial.");
  assert.match(
    usedText({ ...code, used_by: { id: "1", branch_name: "CENTRO", number: null, due_date: "2027-01-08", amount: 10, status: "paid", supplier_name: "LUZ" } }),
    /^Este boleto já está no contas a pagar: LUZ, R\$\s10,00 para 08\/01\/2027, em CENTRO \(já pago\)\.$/,
  );
});
