import assert from "node:assert/strict";
import { test } from "node:test";
import { categoryChoices, fieldProblem, fieldText, setField, shelfItems } from "./shelf-logic.ts";

const row = (id, facing = 0, financing = 0) => ({ id, facing, financing });

test("alterar, aplicar em vários e voltar ao valor gravado", () => {
  const rows = [row("a"), row("b", 6, 2)];
  let drafts = setField({}, rows, "facing", "6");
  assert.deepEqual(Object.keys(drafts), ["a"]);
  assert.equal(fieldText(rows[0], drafts, "facing"), "6");
  assert.equal(fieldText(rows[1], drafts, "financing"), "2");
  drafts = setField(drafts, [rows[1]], "financing", "15");
  assert.deepEqual(shelfItems(drafts), { items: [{ productId: "a", facing: 6, financing: 0 }, { productId: "b", facing: 6, financing: 15 }] });
  assert.deepEqual(setField(drafts, rows, "facing", "").b.facing, "");
  drafts = setField(setField(drafts, [rows[0]], "facing", ""), [rows[1]], "financing", "2");
  assert.deepEqual(drafts, {});
});

test("valor inválido e mais de 500 não vão para a gravação", () => {
  assert.equal(fieldProblem(""), null);
  assert.match(fieldProblem("1,5"), /inteiro/);
  assert.match(shelfItems(setField({}, [row("a")], "facing", "-1")).problem, /^Um produto está/);
  assert.match(shelfItems(setField({}, Array.from({ length: 501 }, (_, n) => row(String(n))), "facing", "1")).problem, /501 produtos/);
});

test("categorias com o caminho, em ordem", () => {
  const choices = categoryChoices([{ id: "3", parent_id: "2", name: "Dor" }, { id: "1", parent_id: null, name: "Medicamentos" }, { id: "2", parent_id: "1", name: "OTC" }]);
  assert.deepEqual(choices.map((item) => item.label), ["Medicamentos", "Medicamentos › OTC", "Medicamentos › OTC › Dor"]);
});
