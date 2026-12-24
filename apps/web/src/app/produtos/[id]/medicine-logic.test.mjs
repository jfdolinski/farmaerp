import assert from "node:assert/strict";
import { test } from "node:test";
import { isMedicine, medicineRows, prescriptionText } from "./medicine-logic.ts";

const none = { active_ingredient: null, ms_registration: null, controlled_class: null, catalog_details: null };

test("a aba só aparece para medicamento", () => {
  assert.equal(isMedicine(none), false);
  assert.equal(isMedicine({ ...none, catalog_details: { is_medicine: false, unit: "UN" } }), false);
  assert.equal(isMedicine({ ...none, catalog_details: { is_medicine: true } }), true);
  assert.equal(isMedicine({ ...none, ms_registration: "2.0001.0001", catalog_details: { is_medicine: false } }), false);
  assert.equal(isMedicine({ ...none, ms_registration: "1.0300.0085" }), true);
  assert.equal(isMedicine({ ...none, catalog_details: { med_stripe: "Vermelha" } }), true);
});

test("tipo de receita pela lista de controle", () => {
  assert.match(prescriptionText("A2"), /Receita A /);
  assert.match(prescriptionText("B1"), /Receita B /);
  assert.match(prescriptionText("C1"), /Controle Especial/);
  assert.match(prescriptionText("antimicrobial"), /antimicrobiano/);
  assert.equal(prescriptionText(null), "Sem receita controlada");
});

test("o que o Catálogo não tem aparece como não informado", () => {
  const rows = Object.fromEntries(medicineRows({ ...none, controlled_class: "B1", catalog_details: { med_dcb: "02204 · clonazepam" } }));
  assert.equal(rows.DCB, "02204 · clonazepam");
  assert.equal(rows["Lista de controle"], "B1");
  assert.equal(rows["Registro no MS"], "Não informado pelo Catálogo");
  assert.equal("Observações" in rows, false);
});
