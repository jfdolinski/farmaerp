import assert from "node:assert/strict";
import { test } from "node:test";
import { launchedText, mailNote, canCredit, taxCents, toCentsOrZero, toRate, addMonths, centsInput, centsText, monthText, shiftMonth, addDays, installmentNumber, planInstallments, toCents, toHundredths } from "./format.ts";

test("valor digitado vira centavos", () => {
  assert.equal(toCents("1.234,56"), 123456);
  assert.equal(toCents("1234.5"), 123450);
  assert.equal(toCents(" 10 "), 1000);
  assert.equal(toCents("0,29"), 29);
  assert.equal(toCents("0"), null);
  assert.equal(toCents("-5"), null);
  assert.equal(toCents("10,123"), null);
  assert.equal(toCents("abc"), null);
  assert.equal(centsText(123405), "1234.05");
  assert.equal(centsInput(900), "9,00");
});

test("parcelas: dividir o total deixa a sobra na última e o mês curto vai para o último dia", () => {
  const plan = { mode: "split", cents: 10000, from: 1, total: 3, firstDue: "2026-01-31", everyDays: null };
  assert.deepEqual(planInstallments(plan), [
    { position: 1, dueDate: "2026-01-31", cents: 3333 },
    { position: 2, dueDate: "2026-02-28", cents: 3333 },
    { position: 3, dueDate: "2026-03-31", cents: 3334 },
  ]);
  assert.deepEqual(planInstallments({ ...plan, cents: 5000, total: 1, firstDue: "2026-12-10" }), [{ position: 1, dueDate: "2026-12-10", cents: 5000 }]);
  assert.equal(addMonths("2026-11-15", 2), "2027-01-15");
  assert.equal(addMonths("2028-01-30", 1), "2028-02-29");
});

test("parcelas: financiamento em andamento repete o valor, da parcela em mãos até a última", () => {
  const plan = { mode: "repeat", cents: 98765, from: 5, total: 48, firstDue: "2027-01-10", everyDays: null };
  const rows = planInstallments(plan);
  assert.equal(rows.length, 44);
  assert.deepEqual(rows[0], { position: 5, dueDate: "2027-01-10", cents: 98765 });
  assert.deepEqual(rows.at(-1), { position: 48, dueDate: "2030-08-10", cents: 98765 });
  assert.equal(planInstallments({ ...plan, from: 1, total: 360 }).length, 120);
  assert.deepEqual(planInstallments({ ...plan, from: 1, total: 3, everyDays: 28 }).map((r) => r.dueDate), ["2027-01-10", "2027-02-07", "2027-03-07"]);
  assert.equal(addDays("2026-12-31", 1), "2027-01-01");
});

test("número do título de cada parcela", () => {
  assert.equal(installmentNumber(" NF 10 ", 1, 1), "NF 10");
  assert.equal(installmentNumber("NF 10", 3, 12), "NF 10 3/12");
  assert.equal(installmentNumber("", 3, 12), "3/12");
  assert.equal(installmentNumber("x".repeat(60), 10, 12).length, 60);
});

test("meses e percentuais", () => {
  assert.equal(monthText("2026-03"), "março de 2026");
  assert.equal(shiftMonth("2026-12", 1), "2027-01");
  assert.equal(shiftMonth("2026-01", -1), "2025-12");
  assert.equal(toHundredths("33,33"), 3333);
  assert.equal(toHundredths("100"), 10000);
  assert.equal(toHundredths("0"), null);
  assert.equal(toHundredths("100,01"), null);
  assert.equal(toHundredths("1,234"), null);
});

test("impostos: alíquota, valor calculado e o que gera crédito", () => {
  assert.equal(toRate("1,65"), 16500);
  assert.equal(toRate("7.6"), 76000);
  assert.equal(toRate("100"), 1000000);
  assert.equal(toRate("100,5"), null);
  assert.equal(toRate("1,23456"), null);
  assert.equal(taxCents(100000, 16500), 1650);
  assert.equal(taxCents(45000, 16500), 743);
  assert.equal(toCentsOrZero("0,00"), 0);
  assert.equal(toCentsOrZero("7,43"), 743);
  assert.equal(toCentsOrZero("x"), null);
  assert.equal(canCredit("cbs"), true);
  assert.equal(canCredit("irrf"), false);
});

test("fatura por e-mail: a frase do que aconteceu", () => {
  const mail = { id: "1", received_at: "2026-12-05T12:00:00Z", read_source: "boleto", amount: 612.35, due_date: "2026-12-15", document_number: null,
    outcome: "updated", previous_amount: 500, previous_due_date: "2026-12-10", resolved: true, files: [] };
  assert.match(mailNote(mail), /^Despesa atualizada para R\$\s612,35, vencimento 15\/12\/2026 \(boleto\): valor era R\$\s500,00 e vencimento era 10\/12\/2026\.$/);
  assert.match(mailNote({ ...mail, previous_due_date: "2026-12-15" }), /: valor era R\$\s500,00\.$/);
  assert.match(mailNote({ ...mail, outcome: "diverged" }), /^Chegou fatura com valor diferente/);
  assert.match(mailNote({ ...mail, outcome: "unread", amount: null, read_source: "none" }), /^Não foi possível ler/);
  assert.match(mailNote({ ...mail, outcome: "unlinked", due_date: null, read_source: "utility" }), /^Fatura sem despesa: R\$\s612,35 \(conta de consumo\)\.$/);
});

test("programação salva diz o que foi lançado", () => {
  assert.equal(launchedText([]), "");
  assert.equal(launchedText(["2026-12-28"]), " Despesa lançada com vencimento em 28/12/2026.");
  assert.equal(launchedText(["2026-12-10", "2027-01-10"]), " Despesas lançadas com vencimento em 10/12/2026 e 10/01/2027.");
});
