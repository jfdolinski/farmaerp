import assert from "node:assert/strict";
import { test } from "node:test";
import { isDeepStrictEqual } from "node:util";
import { barcode, barcodeBars, code128Values, elementText, fieldText, fillText, fitFontSize, packageContent, qrProblem, qrText, SAMPLE_DATA, shown, withoutPrice, formatField, isGtin, labelPages, labelPositions, labelQuantity, PRESETS, shapePath, sheetProblem, splitMoney, textParts } from "./label.ts";
import {
  alignElements, commit, distributeElements, fitElement, freeGroup, freshCopies, matchRatio, moveElements, redo, reorderElements, resizeElement,
  setGroup, startHistory, turnElement, undo, withGroups,
} from "./editor-logic.ts";
import { MODELS } from "./models.ts";
import { sealElements, SEALS } from "./seals.ts";

test("campos no meio da frase: com ou sem acento, e a frase some se faltar um valor", () => {
  const data = { "discount.min_quantity": 3, "discount.total": 25.8, "product.price": 12.9, "discount.pay_quantity": null };
  assert.equal(fillText("Leve {quantidade} por R$ {total}", data), "Leve 3 por R$ 25,80");
  assert.equal(fillText("R$ {PRECO} {preço}", data), "R$ 12,90 12,90");
  assert.equal(fillText("Leve {quantidade} pague {pague}", data), "");
  assert.equal(fillText("Use {outra coisa} {", data), "Use {outra coisa} {");
});

test("quanto vem na embalagem: só quando o nome não deixa dúvida", () => {
  const cases = {
    "DIPIRONA SODICA 500MG 10 COMPRIMIDOS": [10, "comprimido"], "LOSARTANA 50MG 30CPR": [30, "comprimido"], "OMEPRAZOL 20MG C/28 CAPS": [28, "cápsula"],
    "FRALDA GERIATRICA G 40UN": [40, "unidade"], "XAROPE INFANTIL 100ML": [100, "ml"], "SORO 1,5L": [1500, "ml"], "AMOXICILINA 250MG/5ML SUSP 150ML": [150, "ml"],
    "CETOCONAZOL 20MG/G CREME 30G": [30, "grama"], "DIPIRONA 1G 10 COMP": [10, "comprimido"],
    "AMOXICILINA 1G": null, "DIPIRONA 500MG/ML": null, "IBUPROFENO 50MG/5ML": null, "KIT SHAMPOO 200ML": null, "SHAMPOO 200ML + CONDICIONADOR 100ML": null,
    "DICLOFENACO 5 AMP 3ML": null, "VITAMINA 30 CPR + 10 CPR": null, "SORO 4X500ML": null, "ESCOVA DENTAL MACIA": null, "ANTICONCEPCIONAL 1 CPR": null,
  };
  for (const [name, expected] of Object.entries(cases)) {
    assert.deepEqual(packageContent(name), expected && { amount: expected[0], unit: expected[1] }, name);
  }
  const data = { "product.name": "DIPIRONA 10 COMPRIMIDOS", "product.price": 12.9, "discount.price": 0.5 };
  assert.equal(fieldText("product.unit_price", data), "1,29 por comprimido");
  assert.equal(fieldText("discount.unit_price", data), "0,050 por comprimido");
  assert.equal(fieldText("product.unit_price", { ...data, "product.unit": "KG" }), "");
  assert.equal(fieldText("discount.unit_price", { ...data, "discount.price": null }), "");
});

test("QR Code: link com valor codificado, WhatsApp da filial ou digitado, código do produto", () => {
  const qr = { type: "qr", x: 0, y: 0, w: 20, h: 20 };
  const data = { "product.code": "10", "product.barcode": "7891234567895", "product.name": "CREME A&B 10%", "branch.whatsapp": "5541999990000" };
  assert.equal(qrText({ ...qr, qrKind: "link", text: "https://x.com/?p={descrição}" }, data), "https://x.com/?p=CREME%20A%26B%2010%25");
  assert.equal(qrText({ ...qr, qrKind: "whatsapp" }, data), "https://wa.me/5541999990000");
  assert.equal(qrText({ ...qr, qrKind: "whatsapp", phone: "4133330000", text: "Quero {descrição}" }, data), "https://wa.me/554133330000?text=Quero%20CREME%20A%26B%2010%25");
  assert.equal(qrText({ ...qr, qrKind: "whatsapp", text: "Oferta {oferta}" }, data), "https://wa.me/5541999990000");
  assert.equal(qrText({ ...qr, qrKind: "whatsapp" }, {}), "");
  assert.equal(qrText({ ...qr, qrKind: "field", field: "product.barcode" }, data), "7891234567895");
  assert.equal(qrProblem({ ...qr, qrKind: "whatsapp" }), null);
  assert.equal(qrProblem({ ...qr, qrKind: "link", text: "https://x.com/{código}" }), null);
  assert.ok(qrProblem({ ...qr, qrKind: "link", text: "x.com" }));
  assert.ok(qrProblem({ ...qr, qrKind: "whatsapp", phone: "123" }));
});

test("quando mostrar: com desconto, sem desconto e só levando mais de um", () => {
  const one = { "product.price": 10, "discount.price": 8, "discount.min_quantity": 1 };
  const many = { ...one, "discount.min_quantity": 3 };
  const none = { "product.price": 10, "discount.price": null, "discount.min_quantity": null };
  const see = (showWhen) => [one, many, none].map((data) => shown({ type: "text", x: 0, y: 0, w: 1, h: 1, showWhen }, data));
  assert.deepEqual(see(undefined), [true, true, true]);
  assert.deepEqual(see("discount"), [true, true, false]);
  assert.deepEqual(see("no_discount"), [false, false, true]);
  assert.deepEqual(see("quantity"), [false, true, false]);
  assert.deepEqual(see("take_pay"), [false, false, false]);
  const element = { type: "text", x: 0, y: 0, w: 1, h: 1 };
  assert.equal(shown({ ...element, showWhen: "take_pay" }, { ...many, "discount.pay_quantity": 2 }), true);
  assert.equal(shown({ ...element, hidden: true }, one), false);
});

test("maiúsculas não mudam o texto escrito; o preço montado continua em pedaços", () => {
  const text = { type: "text", text: "Só hoje: {descrição}", upper: true };
  assert.deepEqual(textParts(text, { "product.name": "pão" }), [{ text: "SÓ HOJE: PÃO", scale: 1 }]);
  assert.equal(text.text, "Só hoje: {descrição}");
  const price = { type: "field", field: "product.price", prefix: "por r$ ", suffix: " cada", smallPrefix: true, smallCents: true, upper: true };
  assert.deepEqual(textParts(price, { "product.price": 12.9 }).map((part) => part.text), ["POR R$ ", "12", ",90", " CADA"]);
});

test("ajustar a letra leva em conta o espaço entre as linhas", () => {
  const parts = [{ text: "AAAA BBBB", scale: 1 }];
  const size = (lineHeight) => fitFontSize(parts, { width: 10, height: 10, lineHeight }, 40, (value) => value.length * 0.6);
  assert.ok(size(2) < size(undefined));
  assert.equal(size(1.1), size(undefined));
});

test("formas ocupam a caixa inteira, com o traço por dentro", () => {
  for (const shape of ["ellipse", "star", "burst", "ribbon", "balloon"]) {
    const path = shapePath(shape, 40, 20, 2);
    assert.match(path, /^M[\d. LAM]+Z$/, shape);
    // Os pontos: o fim de cada comando (no arco, os dois últimos números).
    const points = [...path.matchAll(/[MLA]([\d. ]+)/g)].map((match) => match[1].trim().split(" ").map(Number).slice(-2));
    const [xs, ys] = [points.map(([x]) => x), points.map(([, y]) => y)];
    assert.deepEqual([Math.min(...xs), Math.max(...xs)], [1, 39], shape);
    if (shape !== "ellipse") assert.deepEqual([Math.min(...ys), Math.max(...ys)], [1, 19], shape);
  }
});

test("selos prontos cabem em qualquer etiqueta, num grupo só, e só usam campos que existem", () => {
  for (const seal of SEALS) {
    for (const { sheet } of [...PRESETS, ...MODELS]) {
      const size = { width: sheet.label_width, height: sheet.label_height };
      const elements = sealElements(seal, size, 7);
      for (const element of elements) {
        assert.equal(element.group, 7);
        assert.deepEqual([fitElement(element, size).x, fitElement(element, size).y], [element.x, element.y], seal.name);
        assert.ok(element.x + element.w <= size.width && element.y + element.h <= size.height, seal.name);
        assert.ok(element.type !== "text" || (element.fontSize >= 3 && element.fontSize <= 300), seal.name);
      }
    }
    const data = { ...SAMPLE_DATA, "discount.pay_quantity": 2 };
    for (const element of seal.elements) if (element.type === "text") assert.doesNotMatch(elementText(element, data), /[{}]|^$/, seal.name);
  }
});

test("grupos: marcar um marca todos, e a cópia vira outro grupo, destravada", () => {
  const list = [{ type: "rect", group: 1 }, { type: "rect" }, { type: "rect", group: 1, locked: true }, { type: "rect", group: 3 }];
  assert.deepEqual(withGroups(list, [2]), [0, 2]);
  assert.deepEqual(withGroups(list, [1, 3]), [1, 3]);
  assert.equal(freeGroup(list), 2);
  assert.deepEqual(setGroup(list, [0, 2], undefined).map((element) => element.group), [undefined, undefined, undefined, 3]);
  const copies = freshCopies(list, list);
  assert.deepEqual(copies.map((element) => element.group), [2, undefined, 2, 4]);
  assert.ok(copies.every((element) => !element.locked));
});

test("ordem das camadas: os marcados andam juntos, sem trocar entre eles nem passar do fim", () => {
  const list = ["a", "b", "c", "d"].map((name) => ({ name }));
  const names = (result) => result.elements.map((element) => element.name).join("");
  const up = reorderElements(list, [0, 1], 1);
  assert.equal(names(up), "cabd");
  assert.deepEqual(up.selected, [1, 2]);
  assert.equal(names(reorderElements(list, [1, 3], 1)), "acbd");
  assert.equal(names(reorderElements(list, [1, 2], -1)), "bcad");
  assert.equal(reorderElements(list, [2, 3], 1).elements, list);
});

test("acertar a caixa à imagem mantém a proporção, também girada, sem sair da etiqueta", () => {
  const label = { width: 60, height: 30 };
  const image = { type: "image", x: 0, y: 0, w: 20, h: 20 };
  assert.deepEqual([matchRatio(image, 2, label).w, matchRatio(image, 2, label).h], [20, 10]);
  assert.deepEqual([matchRatio({ ...image, turn: 90 }, 2, label).w, matchRatio({ ...image, turn: 90 }, 2, label).h], [15, 30]);
});

test("modelos prontos: cabem na folha e na etiqueta, e saem com preço", () => {
  const plain = { "product.name": "DIPIRONA 10 COMP", "product.price": 10, "discount.price": null };
  for (const model of MODELS) {
    assert.equal(sheetProblem(model.sheet), null, model.name);
    if (model.name !== "CARTAZ A4") assert.ok(PRESETS.some((preset) => isDeepStrictEqual(preset.sheet, model.sheet)), model.name);
    for (const element of model.elements) {
      assert.ok(element.x >= 0 && element.y >= 0 && element.x + element.w <= model.sheet.label_width && element.y + element.h <= model.sheet.label_height, `${model.name}: ${element.text ?? element.field ?? element.type}`);
      assert.equal(qrProblem(element), null);
    }
    assert.equal(withoutPrice(model.elements, SAMPLE_DATA), false, model.name);
    // O leve e pague é o único que só serve para produto com a promoção: a emissão avisa.
    assert.equal(withoutPrice(model.elements, plain), model.name === "LEVE E PAGUE", model.name);
  }
});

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

const LABEL = { width: 60, height: 30 };
const box = (x, y, w, h) => ({ type: "rect", x, y, w, h });
const place = ({ x, y, w, h }) => [x, y, w, h];

test("desfazer e refazer: o arrasto inteiro é um passo, e mudar depois de desfazer apaga o refazer", () => {
  let history = startHistory("a");
  assert.equal(undo(history), history);
  history = commit(history, "b");
  history = commit(history, "c", "drag:1");
  history = commit(history, "d", "drag:1");
  assert.equal(commit(history, "d", "x"), history);
  history = undo(history);
  assert.equal(history.now, "b");
  assert.equal(redo(history).now, "d");
  history = undo(history);
  assert.equal(history.now, "a");
  history = commit(redo(history), "e");
  assert.equal(history.now, "e");
  assert.deepEqual(history.future, []);
  for (let i = 0; i < 150; i += 1) history = commit(history, i);
  assert.equal(history.past.length, 100);
});

test("alinhar: um só pela etiqueta, vários pela área deles; os não marcados ficam", () => {
  const list = [box(5, 5, 10, 4), box(30, 10, 20, 10), box(1, 1, 1, 1)];
  assert.deepEqual(alignElements(list, [0], "center", LABEL).map(place), [[25, 5, 10, 4], [30, 10, 20, 10], [1, 1, 1, 1]]);
  assert.deepEqual(place(alignElements(list, [0], "bottom", LABEL)[0]), [5, 26, 10, 4]);
  assert.deepEqual(alignElements(list, [0, 1], "right", LABEL).map(place), [[40, 5, 10, 4], [30, 10, 20, 10], [1, 1, 1, 1]]);
  assert.deepEqual(alignElements(list, [0, 1], "middle", LABEL).map(place)[0], [5, 10.5, 10, 4]);
  assert.equal(alignElements(list, [], "left", LABEL), list);
});

test("distribuir: mesmo espaço entre eles, em qualquer ordem de marcação", () => {
  const list = [box(40, 0, 10, 5), box(0, 0, 10, 5), box(12, 0, 6, 5)];
  assert.deepEqual(distributeElements(list, [0, 1, 2], "x").map(place), [[40, 0, 10, 5], [0, 0, 10, 5], [22, 0, 6, 5]]);
  assert.equal(distributeElements(list, [0, 1], "x"), list);
});

test("mover: gruda no meio da etiqueta e nos outros, anda junto e não sai da etiqueta", () => {
  const list = [box(0, 0, 10, 4), box(20, 20, 10, 4)];
  const magnet = { distance: 1, step: 0.5 };
  // O meio do elemento (5) vai para perto do meio da etiqueta (30).
  const centered = moveElements(list, [0], { x: 24.6, y: 8.3 }, LABEL, magnet);
  assert.deepEqual(place(centered.elements[0]), [25, 8.5, 10, 4]);
  assert.deepEqual(centered.guides, { x: [30, 25], y: [] });
  // Sem ímã, anda de meio em meio milímetro.
  assert.deepEqual(place(moveElements(list, [0], { x: 24.6, y: 8.3 }, LABEL, { distance: 0, step: 0.5 }).elements[0]), [24.5, 8.5, 10, 4]);
  // Os dois marcados param juntos na borda, sem mudar a distância entre eles.
  assert.deepEqual(moveElements(list, [0, 1], { x: 100, y: 100 }, LABEL, magnet).elements.map(place), [[30, 6, 10, 4], [50, 26, 10, 4]]);
});

test("puxar por qualquer lado ou canto: o lado oposto fica parado e o tamanho não some", () => {
  const list = [box(10, 10, 20, 10)];
  const free = { distance: 0, step: 0.5 };
  const pull = (handle, x, y, options = free) => place(resizeElement(list, 0, handle, { x, y }, LABEL, options).elements[0]);
  assert.deepEqual(pull("se", 5, 5), [10, 10, 25, 15]);
  assert.deepEqual(pull("nw", -5, 2), [5, 12, 25, 8]);
  assert.deepEqual(pull("n", 9, -4), [10, 6, 20, 14]);
  assert.deepEqual(pull("w", 100, 0), [29.5, 10, 0.5, 10]);
  assert.deepEqual(pull("e", 100, 0), [10, 10, 50, 10]);
  assert.deepEqual(pull("e", 29.4, 0, { distance: 1, step: 0.5 }), [10, 10, 50, 10]);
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
