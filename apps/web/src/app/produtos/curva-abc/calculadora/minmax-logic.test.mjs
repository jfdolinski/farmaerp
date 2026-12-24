import assert from "node:assert/strict";
import { test } from "node:test";
import { changeSummary, daysText, DEFAULT_COVERAGE, draftOf, minMaxSteps, parseCoverage, savedText, stockText } from "./minmax-logic.ts";

const product = (extra) => ({
  id: "p", code: 1, name: "Produto", path: "Dep › Cat › Sub", curve: "A", average: 90, daysSource: "group", minDays: 5, maxDays: 10,
  minimum: 15, maximum: 30, stock: 12, status: "below", ...extra,
});

test("parseCoverage: confere os oito dias e a ordem mínimo até máximo", () => {
  assert.deepEqual(parseCoverage(draftOf(DEFAULT_COVERAGE)), { days: DEFAULT_COVERAGE });
  assert.match(parseCoverage(draftOf(null)).problem, /curva A/);
  assert.match(parseCoverage({ ...draftOf(DEFAULT_COVERAGE), cMax: "366" }).problem, /curva C/);
  assert.match(parseCoverage({ ...draftOf(DEFAULT_COVERAGE), dMin: "1,5" }).problem, /curva D/);
  assert.match(parseCoverage({ ...draftOf(DEFAULT_COVERAGE), bMin: "16" }).problem, /curva B, os dias de mínimo/);
  assert.deepEqual(parseCoverage({ ...draftOf(DEFAULT_COVERAGE), aMin: " 10 " }).days.aMin, 10);
});

test("daysText e draftOf", () => {
  assert.equal(daysText(5, 10), "5 a 10 dias");
  assert.equal(daysText(null, null), "—");
  assert.equal(draftOf(null).aMin, "");
  assert.equal(draftOf(DEFAULT_COVERAGE).dMax, "35");
});

test("minMaxSteps: a conta por extenso", () => {
  const steps = minMaxSteps(product({}));
  assert.equal(steps[0].formula, "90 ÷ 30 = 3");
  assert.match(steps[1].label, /Mínimo \(5 dias da curva A\)/);
  assert.match(steps[1].formula, /^3 × 5 = 15 → 15 /);
  assert.match(steps[2].formula, /^3 × 10 = 30 → 30 /);
  const rounded = minMaxSteps(product({ average: 7, curve: "D", minDays: 18, maxDays: 35, minimum: 5, maximum: 9 }));
  assert.match(rounded[1].formula, /= 4,2 → 5 /);
  assert.match(rounded[2].formula, /= 8,17 → 9 /);
  assert.match(minMaxSteps(product({ status: "no_curve", curve: null }))[0].formula, /não tem curva/);
  assert.match(minMaxSteps(product({ status: "no_days", minDays: null, maxDays: null }))[0].formula, /Dep › Cat › Sub não tem dias/);
  assert.match(minMaxSteps(product({ status: "no_days", path: null, minDays: null, maxDays: null }))[0].formula, /não está em uma subcategoria/);
  assert.match(minMaxSteps(product({ average: 0, minimum: 0, maximum: 0 }))[1].formula, /mínimo 0 e máximo 0/);
});

test("stockText: o estoque comparado com o mínimo e o máximo", () => {
  assert.match(stockText(product({})), /Faltam 3 para o mínimo e 18 para o máximo/);
  assert.match(stockText(product({ stock: 40, status: "above" })), /Sobram 10 acima/);
  assert.match(stockText(product({ stock: 20, status: "within" })), /entre o mínimo e o máximo/);
  assert.equal(stockText(product({ minimum: null, maximum: null, status: "no_days" })), "Estoque de agora: 12 un.");
});

test("changeSummary: a prévia e o resultado da gravação em palavras", () => {
  const change = (extra) => ({ total: 10, changed: 0, new: 0, removed: 0, up: 0, down: 0, locked: 0, ...extra });
  assert.match(changeSummary(change({}), false), /^Nada muda: .*10 produtos com mínimo e máximo/);
  assert.match(changeSummary(change({}), true), /^Nada mudou/);
  assert.equal(changeSummary(change({ changed: 4, new: 1, up: 2, down: 1 }), false), "4 produtos mudam: 1 ganha mínimo e máximo, 2 sobem, 1 desce.");
  assert.equal(changeSummary(change({ changed: 1, removed: 1, locked: 2 }), true), "1 produto mudou: 1 fica sem mínimo e máximo. 2 produtos travados ficam como estão.");
  assert.match(changeSummary(change({ locked: 1 }), false), /1 produto travado fica como está\.$/);
});

test("savedText", () => {
  assert.equal(savedText(15, 30, false), "15 a 30");
  assert.equal(savedText(1500, 3000, true), "1.500 a 3.000 (travado)");
  assert.equal(savedText(null, null, false), "—");
});

test("faceamento e financiamento: vazio vale zero, só número inteiro", async () => {
  const { parseShelf } = await import("./minmax-logic.ts");
  const fields = (extra) => ({ facing: "", facingUntil: "", financing: "", financingUntil: "", ...extra });
  assert.deepEqual(parseShelf(fields({ facing: " 6 ", facingUntil: "2027-01-31" })), { facing: 6, facingUntil: "2027-01-31", financing: 0, financingUntil: null });
  assert.match(parseShelf(fields({ financing: "1,5" })).problem, /inteiros/);
  assert.match(parseShelf(fields({ facing: "-1" })).problem, /inteiros/);
  assert.match(parseShelf(fields({ facingUntil: "0027-01-31" })).problem, /ano completo/);
});

test("faceamento e financiamento: grava só as filiais que mudaram", async () => {
  const { shelfChanges } = await import("./minmax-logic.ts");
  const saved = { facing: "6", facingUntil: "", financing: "0", financingUntil: "" };
  const rows = ["A", "B", "C"].map((name) => ({ branch_id: name, branch_name: `LOJA ${name}`, saved }));
  const found = shelfChanges(rows, { A: { ...saved, financing: "" }, B: { ...saved, facingUntil: "2027-01-31" } });
  assert.deepEqual(found.changes.map((change) => [change.branchId, change.item.facingUntil]), [["B", "2027-01-31"]]);
  assert.match(shelfChanges(rows, { C: { ...saved, facing: "x" } }).problem, /^LOJA C: /);
});

test("motivos de produto sem mínimo e máximo, com o que fazer", async () => {
  const { gapLines } = await import("./minmax-logic.ts");
  const none = { noCurve: 0, noCategory: 0, noDays: 0, ready: 10, curveRan: true };
  assert.deepEqual(gapLines(none), []);
  const lines = gapLines({ ...none, noCurve: 1500, noCategory: 1, noDays: 320 });
  assert.deepEqual(lines.map((line) => line.text), ["320 produtos em subcategoria sem dias de cobertura", "1 produto sem subcategoria no cadastro", "1.500 produtos sem curva ABC"]);
  assert.match(lines[2].action, /recálculo depois de vender/);
  assert.match(gapLines({ ...none, noCurve: 5, curveRan: false })[0].action, /Recalcular agora/);
});
