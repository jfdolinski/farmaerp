// Sugestão do Catálogo na tela do produto. Roda com `npm test -w apps/web`.
import assert from "node:assert/strict";
import { test } from "node:test";
import { catalogLinkReasonText, catalogLookupCodes } from "./catalog-lookup.ts";

test("consulta só o código principal", () => {
  assert.deepEqual(
    catalogLookupCodes([
      { code: "7891111111111", is_internal: false, is_primary: false },
      { code: "7892222222222", is_internal: false, is_primary: true },
      { code: "7893333333333", is_internal: false, is_primary: false },
    ]),
    ["7892222222222"],
  );
});

test("principal interno ou sem principal: não consulta nada", () => {
  assert.deepEqual(catalogLookupCodes([{ code: "2000000000017", is_internal: true, is_primary: true }]), []);
  assert.deepEqual(catalogLookupCodes([{ code: "7891111111111", is_internal: false, is_primary: false }]), []);
  assert.deepEqual(catalogLookupCodes([]), []);
});

test("motivo de não vincular sozinho", () => {
  assert.equal(catalogLinkReasonText({ reason: "linked_now" }), null);
  assert.equal(catalogLinkReasonText({ reason: "not_stored", code: "7891111111111" }), null);
  assert.equal(catalogLinkReasonText({ reason: "linked" }), null);
  assert.match(catalogLinkReasonText({ reason: "unlinked" }).text, /tirou o vínculo/);
  assert.match(catalogLinkReasonText({ reason: "several" }).text, /mais de um item/);
  assert.match(catalogLinkReasonText({ reason: "pending" }).text, /pendente/);
  assert.match(catalogLinkReasonText({ reason: "no_key" }).text, /chave do Catálogo/);
  assert.deepEqual(
    catalogLinkReasonText({ reason: "used", productId: "p1", productCode: 1990, productName: "CALAMED GEL" }).product,
    { id: "p1", label: "1990 · CALAMED GEL" },
  );
});
