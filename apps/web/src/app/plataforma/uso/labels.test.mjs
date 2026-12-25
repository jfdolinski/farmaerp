import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { counts, repeated, screenPattern, tabCode } from "../../shell/usage-logic.ts";
import { changeText, everyDay, screenRows } from "./labels.ts";
import { DISPLAY_SCREENS, PDV_SCREENS, SCREENS, STAFF_SCREENS, WEB_SCREENS } from "./screens.ts";

const ROOT = fileURLToPath(new URL("../..", import.meta.url));
// Sem sessão, de passagem (só redireciona) ou da própria plataforma: não contam.
const OUTSIDE = [/^\/plataforma(\/|$)/, /^\/login$/, /^\/cadastro(\/|$)/, /^\/app-equipe\//, /^\/entrar-pelo-pdv$/, /^\/trocar-senha$/, /^\/caixas\/\[id\]$/];

const pages = readdirSync(ROOT, { recursive: true })
  .filter((file) => file.split(sep).at(-1) === "page.tsx")
  .map((file) => ({ file, route: `/${relative(ROOT, join(ROOT, file, "..")).split(sep).join("/")}` }))
  .filter(({ route }) => !OUTSIDE.some((pattern) => pattern.test(route)));

test("toda tela da retaguarda está no catálogo, com nome, e nenhuma sobra", () => {
  assert.deepEqual(Object.keys(WEB_SCREENS).sort(), pages.map(({ route }) => route).sort());
});

test("toda aba escrita na página tem nome no catálogo", () => {
  for (const { file, route } of pages) {
    for (const [, id] of readFileSync(join(ROOT, file), "utf8").matchAll(/\bid: "([a-z-]+)",\s*label:/g)) {
      assert.ok(WEB_SCREENS[route].tabs?.[id], `${route}: ${id}`);
    }
  }
});

test("os códigos passam na regra do banco (nada de número nem identificador)", () => {
  for (const [screen, { tabs = {} }] of Object.entries(WEB_SCREENS)) {
    assert.match(screen, /^(\/|(\/([a-z]+(-[a-z]+)*|\[[a-zA-Z]{1,30}\]))+)$/);
    for (const tab of Object.keys(tabs)) assert.match(tab, /^[a-z]+(-[a-z]+)*$/);
  }
});

test("toda janela do PDV com nome está no catálogo, e nenhuma sobra", () => {
  const lib = fileURLToPath(new URL("../../../../../pdv/lib", import.meta.url));
  const names = new Set();
  for (const file of readdirSync(lib, { recursive: true }).filter((name) => name.endsWith(".dart"))) {
    const code = readFileSync(join(lib, file), "utf8");
    for (const [, text] of code.matchAll(/RouteSettings\(name: ([^)]+)\)/g)) for (const [, name] of text.matchAll(/'([^']+)'/g)) names.add(name);
  }
  const usage = readFileSync(join(lib, "core", "screen_usage.dart"), "utf8");
  // As telas de fundo e as etapas do tablet são escritas em screen_usage.dart.
  const base = ["entrada", "abertura-caixa", "caixa", "orcamento", "autoatendimento", "pagamento"];
  for (const name of [...base, ...Object.keys(DISPLAY_SCREENS)]) assert.ok(usage.includes(`'${name}'`), name);
  assert.deepEqual(Object.keys(PDV_SCREENS).sort(), [...new Set([...names, ...base])].sort());
  for (const name of Object.keys({ ...PDV_SCREENS, ...DISPLAY_SCREENS })) assert.match(name, /^[a-z]+(-[a-z]+)*$/);
});

test("toda tela do Suri Equipe está no catálogo, e nenhuma sobra", () => {
  const lib = fileURLToPath(new URL("../../../../../staff_app/lib", import.meta.url));
  const names = [...readFileSync(join(lib, "usage.dart"), "utf8").matchAll(/=> '([a-z-]+)'/g)].map(([, name]) => name);
  assert.deepEqual(Object.keys(STAFF_SCREENS).sort(), ["inicio", ...names].sort());
});

test("o registro aberto sai do caminho", () => {
  const id = "019a0000-0000-7000-8000-000000000001";
  assert.equal(screenPattern("/", {}), "/");
  assert.equal(screenPattern("/vendas", {}), "/vendas");
  assert.equal(screenPattern(`/vendas/${id}`, { id }), "/vendas/[id]");
  assert.equal(screenPattern(`/nfe-correcao/sale/${id}`, { kind: "sale", id }), "/nfe-correcao/[kind]/[id]");
  assert.equal(screenPattern("/x/a%20b", { id: "a b" }), "/x/[id]");
  assert.equal(tabCode(id), "registro");
  assert.equal(tabCode("itens"), "itens");
  assert.equal(tabCode(""), "");
});

test("a plataforma não conta, e a mesma tela montada em seguida conta uma vez", () => {
  assert.equal(counts("/plataforma/uso"), false);
  assert.equal(counts("/vendas"), true);
  assert.equal(repeated(undefined, "/vendas|", 1000), false);
  assert.equal(repeated({ key: "/vendas|", at: 1000 }, "/vendas|", 1500), true);
  assert.equal(repeated({ key: "/vendas|", at: 1000 }, "/estoque|", 1500), false);
  assert.equal(repeated({ key: "/vendas|", at: 1000 }, "/vendas|", 2500), false);
});

test("telas: abas juntas na linha da tela, e as que ninguém abriu com zero", () => {
  const item = (screen, tab, opened) => ({ app: "web", screen, tab, opened, clients: 1, people: 2, last_opened_at: "2026-12-25T12:00:00Z" });
  const rows = screenRows([item("/vendas/[id]", "", 9), item("/vendas/[id]", "resumo", 3), item("/vendas/[id]", "itens", 7), item("/antiga", "", 1)], "", SCREENS);
  assert.equal(rows.length, Object.values(SCREENS).flatMap(Object.keys).length + 1);
  const sale = rows.find((row) => row.path === "/vendas/[id]");
  assert.deepEqual([sale.name, sale.opened, sale.people, sale.tabs], ["Venda", 9, 2, "Itens 7 · Resumo 3"]);
  assert.equal(rows.find((row) => row.path === "/estoque").opened, 0);
  assert.equal(rows.find((row) => row.path === "/antiga").name, "/antiga");
});

test("comparação com o período anterior", () => {
  const board = { since: "2026-01-01", previous_from: "2026-02-01" };
  assert.equal(changeText(15, 10, board), "Subiu 50%");
  assert.equal(changeText(5, 10, board), "Caiu 50%");
  assert.equal(changeText(10, 10, board), "Igual");
  assert.equal(changeText(5, 0, board), "Começou a usar");
  assert.equal(changeText(0, 0, board), "Sem uso");
  assert.equal(changeText(15, 10, { ...board, since: "2026-02-10" }), "Sem período anterior");
  assert.equal(changeText(0, 0, { ...board, since: null }), "Sem período anterior");
});

test("dia a dia inclui os dias sem uso", () => {
  const days = everyDay({ from: "2026-02-27", to: "2026-03-02", days: [{ day: "2026-02-28", opened: 4, people: 1 }] });
  assert.deepEqual(days.map((d) => [d.day, d.opened]), [["2026-02-27", 0], ["2026-02-28", 4], ["2026-03-01", 0], ["2026-03-02", 0]]);
});
