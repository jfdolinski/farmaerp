import assert from "node:assert/strict";
import { test } from "node:test";
import { relatedFamilies, withFamilies } from "./price-family.ts";

const member = (id) => ({ product_id: id, product_name: `PRODUTO ${id}` });

test("cada linha recebe os outros produtos da família, sem ela mesma", () => {
  const families = { "f1:b1": [member("a"), member("b"), member("c")] };
  const items = [
    { product_id: "a", family: { id: "f1", name: "FAMÍLIA", key: "f1:b1" } },
    { product_id: "b", family: { id: "f1", name: "FAMÍLIA", key: "f1:b1" } },
    { product_id: "z", family: null },
  ];
  const [a, b, z] = withFamilies(items, families);
  assert.deepEqual(a.family.products.map((p) => p.product_id), ["b", "c"]);
  assert.deepEqual(b.family.products.map((p) => p.product_id), ["a", "c"]);
  assert.equal(z.family, null);
});

test("família que não veio na lista fica sem produtos, sem quebrar a tela", () => {
  const [row] = withFamilies([{ product_id: "a", family: { id: "f9", name: "X", key: "f9:b1" } }], undefined);
  assert.deepEqual(row.family.products, []);
});

test("os relacionados aparecem uma vez por família, sem os que já estão na lista", () => {
  const families = { "f1:b1": [member("a"), member("b"), member("c"), member("d")] };
  const family = { id: "f1", name: "FAMÍLIA", key: "f1:b1" };
  const items = withFamilies([{ product_id: "a", family }, { product_id: "b", family }, { product_id: "z", family: null }], families);
  const groups = relatedFamilies(items);
  assert.equal(groups.length, 1);
  assert.deepEqual(groups[0].items.map((item) => item.product_id), ["a", "b"]);
  assert.deepEqual(groups[0].products.map((p) => p.product_id), ["c", "d"]);
});
