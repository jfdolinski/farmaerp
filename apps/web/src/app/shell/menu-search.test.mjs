// Pesquisa das telas do menu. Roda com `npm test -w apps/web`.
import assert from "node:assert/strict";
import { test } from "node:test";
import { searchScreens } from "./menu-search.ts";

const groups = [
  { label: "Vendas", links: [{ href: "/vendas", label: "Vendas" }, { href: "/devolucoes", label: "Devoluções" }] },
  { label: "Compras", links: [{ href: "/notas", label: "Entrada de mercadoria" }, { href: "/precos-pendentes", label: "Preços pendentes" }] },
  { label: "Fiscal", links: [{ href: "/notas-fiscais", label: "Notas fiscais" }] },
];
const hrefs = (query) => searchScreens(groups, query).map((item) => item.href);

test("vazio não lista nada", () => {
  assert.deepEqual(hrefs("   "), []);
});

test("ignora acento e maiúsculas", () => {
  assert.deepEqual(hrefs("PRECOS"), ["/precos-pendentes"]);
  assert.deepEqual(hrefs("devolucoes"), ["/devolucoes"]);
});

test("acha pelo nome do grupo e exige todas as palavras", () => {
  assert.deepEqual(hrefs("compras"), ["/notas", "/precos-pendentes"]);
  assert.deepEqual(hrefs("compras entrada"), ["/notas"]);
});

test("quem começa com a palavra vem primeiro e traz o grupo", () => {
  const found = searchScreens(groups, "notas");
  assert.deepEqual(found.map((item) => item.href), ["/notas-fiscais"]);
  assert.equal(found[0].group, "Fiscal");
  assert.deepEqual(hrefs("ven"), ["/vendas", "/devolucoes"]);
});

test("a mesma tela nos favoritos aparece uma vez", () => {
  const withFavorites = [{ label: "Favoritos", links: [{ href: "/vendas", label: "Vendas" }] }, ...groups];
  assert.deepEqual(searchScreens(withFavorites, "vendas").map((item) => item.href), ["/vendas", "/devolucoes"]);
});
