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

// O caixa e o Suri Equipe usam os mesmos códigos, no campo deles (ReasonField).
const APPS = ["pdv", "staff_app"].flatMap((app) => {
  const lib = fileURLToPath(new URL(`../../../../${app}/lib`, import.meta.url));
  return readdirSync(lib, { recursive: true })
    .filter((file) => file.endsWith(".dart"))
    .map((file) => ({ file: `${app}/${file.split(sep).join("/")}`, code: readFileSync(join(lib, file), "utf8") }));
});

test("no caixa e no Suri Equipe, o motivo também só pelo ReasonField", () => {
  for (const { file, code } of APPS) {
    if (file.endsWith("/reason_field.dart")) continue;
    assert.ok(!/InputDecoration\(\s*labelText: [^\n]*'Motivo/.test(code), `${file}: use ReasonField e ponha a tela em places.ts`);
  }
});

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
    // O código escolhido por condição: place={x ? "a.b" : "c.d"}.
    for (const [, choice] of code.matchAll(/\bplace=\{([^}\n]+)\}/g))
      for (const [, place] of choice.matchAll(/"([a-z_]+\.[a-z_]+)"/g)) used.add(place);
    for (const [, place] of code.matchAll(/reasonField\("[^"]+", "([a-z_.]+)"\)/g)) used.add(place);
  }
  for (const { code } of APPS) {
    for (const [, line] of code.matchAll(/\bplace: ([^\n]+)/g)) for (const [, place] of line.matchAll(/'([a-z_]+\.[a-z_]+)'/g)) used.add(place);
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

test("cada cadastro tem as suas telas; código desconhecido não aparece na lista", () => {
  assert.deepEqual(placeGroups(true).map(({ group }) => group), ["Plataforma"]);
  assert.ok(placeGroups(false).every(({ places }) => places.every(({ place }) => !place.platform)));
  assert.deepEqual(placeNames(["stock.movement", "tela.nova"]), ["Movimentar o estoque"]);
  assert.deepEqual(placeNames(["*"]), ["Todas as telas"]);
});
