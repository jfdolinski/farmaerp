import assert from "node:assert/strict";
import { test } from "node:test";
import { quantityField, refreshSuggested, statusAgainst } from "./checkin-scan.ts";

test("quantityField: vírgula decimal, sem milhar, até 3 casas", () => {
  assert.equal(quantityField(24), "24");
  assert.equal(quantityField(1234.5), "1234,5");
  assert.equal(quantityField(0.1 + 0.2), "0,3");
});

test("statusAgainst: abaixo, confere ou passou da sugestão; inválido ou sem sugestão não diz nada", () => {
  assert.equal(statusAgainst("23", 24), "under");
  assert.equal(statusAgainst("24", 24), "match");
  assert.equal(statusAgainst("24,0", 24), "match");
  assert.equal(statusAgainst("25", 24), "over");
  assert.equal(statusAgainst("x", 24), undefined);
  assert.equal(statusAgainst("24", undefined), undefined);
});

test("refreshSuggested: troca só o que ainda estava com a sugestão antiga", () => {
  const counts = { a: "24", b: "5", c: "" };
  const result = refreshSuggested(counts, { a: 24, b: 6, c: 1 }, { a: 12, b: 3, c: 2, d: 7 });
  assert.deepEqual(result, { a: "12", b: "5", c: "", d: "7" });
});
