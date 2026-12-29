import assert from "node:assert/strict";
import { test } from "node:test";
import { barcode, barcodeBars, code128Values, elementText, fitFontSize, formatField, isGtin, labelPages, labelPositions, labelQuantity, PRESETS, sheetProblem, splitMoney, textParts } from "./label.ts";
import { fitElement, turnElement } from "./editor-logic.ts";

test("campos saem formatados: preço, percentual, quantidade e data", () => {
  assert.equal(formatField("product.price", 12.9), "12,90");
  assert.equal(formatField("product.price", "1234.5"), "1.234,50");
  assert.equal(formatField("discount.percent", 20), "20%");
  assert.equal(formatField("discount.percent", 22.5), "22,5%");
  assert.equal(formatField("discount.percent", 22.56), "22,56%");
  assert.equal(formatField("discount.min_quantity", 2), "2");
  assert.equal(formatField("discount.valid_until", "2026-12-31"), "31/12/2026");
  assert.equal(formatField("product.name", null), "");
  assert.deepEqual(splitMoney("1.234,50"), ["1.234", ",50"]);
});

test("texto do elemento: fixo, campo com prefixo e sufixo, e campo vazio some inteiro", () => {
  assert.equal(elementText({ type: "text", x: 0, y: 0, w: 1, h: 1, text: "OFERTA" }, {}), "OFERTA");
  const price = { type: "field", x: 0, y: 0, w: 1, h: 1, field: "discount.price", prefix: "R$ ", suffix: " cada" };
  assert.equal(elementText(price, { "discount.price": 9.99 }), "R$ 9,99 cada");
  assert.equal(elementText(price, {}), "");
});

test("preço montado: R$ e centavos menores e no alto", () => {
  const price = { type: "field", x: 0, y: 0, w: 1, h: 1, field: "product.price", prefix: "R$ ", suffix: " cada", smallCents: true, smallPrefix: true };
  assert.deepEqual(textParts(price, { "product.price": 12.9 }), [
    { text: "R$ ", scale: 0.45, raised: true },
    { text: "12", scale: 1 },
    { text: ",90", scale: 0.55, raised: true },
    { text: " cada", scale: 1 },
  ]);
  assert.deepEqual(textParts({ ...price, smallPrefix: undefined, smallCents: false }, { "product.price": 12.9 }), [{ text: "R$ 12,90 cada", scale: 1 }]);
  assert.deepEqual(textParts(price, {}), []);
});

test("ajuste da letra: diminui até caber, sem partir palavra, e respeita o limite de linhas", () => {
  // Letra de mentira: cada caractere tem metade do tamanho da letra. 72 pt = 25,4 mm.
  const measure = (text) => text.length * 0.5;
  const parts = [{ text: "AAAA BBBB", scale: 1 }];
  const big = { width: 200, height: 200 };
  assert.equal(fitFontSize(parts, big, 20, measure), 20);
  // Numa linha só: 9 caracteres em 30 mm.
  const one = fitFontSize(parts, { width: 30, height: 200, maxLines: 1 }, 40, measure);
  assert.ok(9 * 0.5 * one * (25.4 / 72) <= 30 && one >= 18, String(one));
  // Em duas linhas cabe maior.
  assert.ok(fitFontSize(parts, { width: 30, height: 200 }, 40, measure) > one);
  // A altura também limita, e o mínimo é 3.
  assert.ok(fitFontSize(parts, { width: 200, height: 5 }, 40, measure) <= 13);
  assert.equal(fitFontSize(parts, { width: 1, height: 1 }, 40, measure), 3);
});

test("girar 90 graus troca largura por altura em volta do centro e fica dentro da etiqueta", () => {
  const label = { width: 60, height: 25 };
  const element = { type: "text", text: "A", x: 20, y: 10, w: 20, h: 4 };
  const turned = turnElement(element, label);
  assert.deepEqual({ ...turned, text: undefined }, { type: "text", text: undefined, x: 28, y: 2, w: 4, h: 20, turn: 90 });
  let back = turned;
  for (let i = 0; i < 3; i += 1) back = turnElement(back, label);
  assert.equal(back.turn, undefined);
  assert.deepEqual([back.x, back.y, back.w, back.h], [20, 10, 20, 4]);
  assert.equal(turnElement({ ...element, w: 50 }, label).h, 25);
  assert.equal(fitElement({ ...element, x: 55 }, label).x, 40);
});

test("formatos prontos cabem na folha, e o aviso diz o que sobra", () => {
  for (const preset of PRESETS) assert.equal(sheetProblem(preset.sheet), null, preset.name);
  const sheet = { ...PRESETS[0].sheet, columns: 4 };
  assert.match(sheetProblem(sheet), /largura/);
  assert.match(sheetProblem({ ...PRESETS[0].sheet, rows: 12 }), /altura/);
  const positions = labelPositions(PRESETS[0].sheet);
  assert.equal(positions.length, 33);
  assert.deepEqual(positions[0], { left: 7.2, top: 8.8 });
  assert.deepEqual(positions[1], { left: 7.2 + 66, top: 8.8 });
  assert.deepEqual(positions[3], { left: 7.2, top: 8.8 + 25.4 });
});

test("GTIN: confere o dígito verificador", () => {
  assert.equal(isGtin("7891234567895"), true);
  assert.equal(isGtin("7891234567890"), false);
  assert.equal(isGtin("96385074"), true);
  assert.equal(isGtin("123"), false);
});

test("EAN-13 e EAN-8: 95 e 67 módulos, com as guardas nos lugares", () => {
  const ean13 = barcode("7891234567895");
  assert.equal(ean13.kind, "ean");
  assert.equal(ean13.bits.length, 95);
  assert.equal(ean13.bits.slice(0, 3), "101");
  assert.equal(ean13.bits.slice(45, 50), "01010");
  assert.equal(ean13.bits.slice(-3), "101");
  // 4006381333931, conferido com outra biblioteca de código de barras.
  assert.equal(
    barcode("4006381333931").bits,
    "10100011010100111010111101111010001001011001101010100001010000101000010111010010000101100110101",
  );
  const ean8 = barcode("96385074");
  assert.equal(ean8.bits.length, 67);
  assert.equal(ean8.bits.slice(31, 36), "01010");
});

test("Code 128 para o que não é GTIN: início B, verificador e parada", () => {
  // Verificador: início mais cada valor vezes a posição, resto de 103.
  assert.deepEqual(code128Values("AB"), [104, 33, 34, (104 + 33 + 68) % 103]);
  const code = barcode("10234");
  assert.equal(code.kind, "code128");
  // Cada símbolo tem 11 módulos; a parada tem 13.
  assert.equal(code.bits.length, (1 + 5 + 1) * 11 + 13);
  assert.equal(code.bits.slice(0, 11), "11010010000");
  assert.equal(code.bits.slice(-13), "1100011101011");
  assert.equal(barcode(""), null);
  assert.equal(barcode("ação"), null);
  assert.equal(barcode("x".repeat(31)), null);
});

test("barras viram retângulos juntando os módulos vizinhos", () => {
  assert.deepEqual(barcodeBars("1100101"), [{ x: 0, width: 2 }, { x: 4, width: 1 }, { x: 6, width: 1 }]);
});

test("quantidade de etiquetas fica entre 1 e 999", () => {
  assert.equal(labelQuantity("3"), 3);
  assert.equal(labelQuantity(2.9), 2);
  assert.equal(labelQuantity(""), 1);
  assert.equal(labelQuantity("abc"), 1);
  assert.equal(labelQuantity(-4), 1);
  assert.equal(labelQuantity(5000), 999);
});

test("etiquetas são distribuídas nas folhas, pulando as posições já usadas da primeira", () => {
  const items = [{ data: "A", quantity: 2 }, { data: "B", quantity: 3 }];
  assert.deepEqual(labelPages(items, 4), [["A", "A", "B", "B"], ["B"]]);
  assert.deepEqual(labelPages(items, 4, 3), [[null, null, "A", "A"], ["B", "B", "B"]]);
  // Posição inicial fora da folha fica na última; rolo (1 por folha) dá uma folha por etiqueta.
  assert.deepEqual(labelPages([{ data: "A", quantity: 1 }], 3, 99), [[null, null, "A"]]);
  assert.deepEqual(labelPages(items, 1, 5), [["A"], ["A"], ["B"], ["B"], ["B"]]);
  assert.deepEqual(labelPages([], 4, 2), []);
});
