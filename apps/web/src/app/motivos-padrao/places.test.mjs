import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join, sep } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { misfits, placeGroups, placeNames, REASON_PLACES, reasonsFor } from "./places.ts";

const ROOT = fileURLToPath(new URL("..", import.meta.url));
const screens = readdirSync(ROOT, { recursive: true })
  .filter((file) => file.endsWith(".tsx"))
  .map((file) => ({ file: file.split(sep).join("/"), code: readFileSync(join(ROOT, file), "utf8") }));

test("nenhuma tela escreve o campo de motivo por fora do ReasonInput", () => {
  for (const { file, code } of screens) {
    if (file === "shell/reason-input.tsx") continue;
    for (const piece of code.split(/<(?=input\b|textarea\b)/).slice(1)) {
      const tag = piece.slice(0, piece.indexOf("/>"));
      if (/type="hidden"/.test(tag)) continue;
      assert.doesNotMatch(tag, /name="\w*reason\w*"|value=\{[\w.]*reason\}/i, `${file}: use <ReasonInput place="..."> e ponha a tela em places.ts`);
    }
  }
});

test("toda tela do cadastro tem campo, e todo campo está no cadastro", () => {
  const used = new Set();
  for (const { code } of screens) {
    for (const [, place] of code.matchAll(/place="([a-z_.]+)"/g)) used.add(place);
    for (const [, place] of code.matchAll(/reasonField\("[^"]+", "([a-z_.]+)"\)/g)) used.add(place);
  }
  assert.deepEqual([...used].sort(), Object.keys(REASON_PLACES).sort());
});

test("os códigos passam na regra do banco", () => {
  for (const code of Object.keys(REASON_PLACES)) assert.match(code, /^[a-z_]+(\.[a-z_]+)*$/);
});

test("a tela oferece os motivos dela e os de todas, do tamanho que ela aceita", () => {
  const options = [
    { reason: "CURTO", places: ["*"], default_places: ["nfce.cancel"] },
    { reason: "CLIENTE DESISTIU DA COMPRA", places: ["nfce.cancel"], default_places: ["nfce.cancel"] },
    { reason: "ENTRADA DE OUTRA TELA QUALQUER", places: ["stock.movement"], default_places: [] },
  ];
  assert.deepEqual(reasonsFor(options, "nfce.cancel", REASON_PLACES["nfce.cancel"]), {
    texts: ["CLIENTE DESISTIU DA COMPRA"],
    preset: "CLIENTE DESISTIU DA COMPRA",
  });
  assert.deepEqual(reasonsFor(options, "task.cancel", REASON_PLACES["task.cancel"]), { texts: ["CURTO"], preset: "" });
  // Promoções do produto nunca vem preenchida.
  const promo = [{ reason: "PROMO", places: ["*"], default_places: ["discount.promotions"] }];
  assert.equal(reasonsFor(promo, "discount.promotions", REASON_PLACES["discount.promotions"]).preset, "");
});

test("avisa as telas em que o texto não cabe", () => {
  assert.deepEqual(misfits("CURTO", ["nfce.cancel", "stock.movement"], false), ["Cancelar NFC-e (mínimo de 15 letras)"]);
  assert.deepEqual(misfits("", ["nfce.cancel"], false), []);
  assert.deepEqual(misfits("OI", ["*"], true), ["Entrar para alterar (mínimo de 5 letras)"]);
});

test("cada cadastro tem as suas telas; código do PDV aparece como tela do PDV", () => {
  assert.deepEqual(placeGroups(true).map(({ group }) => group), ["Plataforma"]);
  assert.ok(placeGroups(false).every(({ places }) => places.every(({ place }) => !place.platform)));
  assert.deepEqual(placeNames(["stock.movement", "cash.supply"]), ["Movimentar o estoque", "Telas do PDV (em breve)"]);
  assert.deepEqual(placeNames(["*"]), ["Todas as telas"]);
});
