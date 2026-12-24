import assert from "node:assert/strict";
import { test } from "node:test";
import { kindsText, monthRange, periodText } from "./labels.ts";

test("mês passado e mês corrente", () => {
  assert.deepEqual(monthRange("2026-12-24", -1), { from: "2026-11-01", to: "2026-11-30" });
  assert.deepEqual(monthRange("2026-12-24", 0), { from: "2026-12-01", to: "2026-12-24" });
  // Virada de ano e fevereiro bissexto.
  assert.deepEqual(monthRange("2027-01-05", -1), { from: "2026-12-01", to: "2026-12-31" });
  assert.deepEqual(monthRange("2028-03-31", -1), { from: "2028-02-01", to: "2028-02-29" });
});

test("período: mês fechado pelo nome, o resto pelas datas", () => {
  assert.equal(periodText("2026-11-01", "2026-11-30"), "novembro de 2026");
  assert.equal(periodText("2026-11-01", "2026-11-29"), "01/11/2026 a 29/11/2026");
  assert.equal(periodText("2026-11-15", "2026-12-14"), "15/11/2026 a 14/12/2026");
});

test("tipos: todos ou a lista pelo nome", () => {
  assert.equal(kindsText(["nfce", "nfe", "events", "purchases", "sefaz", "imported"]), "Todos");
  assert.equal(kindsText(["imported", "nfce"]), "NFC-e emitidas, Importados");
});
