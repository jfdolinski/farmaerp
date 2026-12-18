import assert from "node:assert/strict";
import { test } from "node:test";
import { discountPercent, priceParts } from "./price-parts.ts";

test("separa reais e centavos", () => {
  assert.deepEqual(priceParts(12.9), { reais: "12", cents: "90" });
  assert.deepEqual(priceParts(0.05), { reais: "0", cents: "05" });
  assert.deepEqual(priceParts(1234.5), { reais: "1.234", cents: "50" });
  // Erro de ponto flutuante não vira 99 centavos.
  assert.deepEqual(priceParts(8.999999999), { reais: "9", cents: "00" });
});

test("percentual de desconto só quando o preço ficou menor", () => {
  assert.equal(discountPercent(12.9, 15.9), "18,9");
  assert.equal(discountPercent(9, 10), "10");
  assert.equal(discountPercent(10, 10), null);
  assert.equal(discountPercent(10, null), null);
});
