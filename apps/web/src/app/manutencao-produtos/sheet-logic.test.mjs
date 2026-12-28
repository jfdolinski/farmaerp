// Regras da planilha de manutenção de produtos. Roda com `npm test -w apps/web`.
import assert from "node:assert/strict";
import { test } from "node:test";
import {
  applyCells,
  baseValue,
  buildItems,
  cellKey,
  changedIds,
  COLUMN_BY_FIELD,
  COLUMNS,
  discardProducts,
  lockReason,
  MAX_PRODUCTS,
  NO_EDITS,
  parseCell,
  changeFilter,
  fillInputs,
  filterQuery,
  gridWindow,
  invertedPeriod,
  NO_FILTERS,
  offerFor,
  parseClipboard,
  parseDecimal,
  parseSheetPrefs,
  planPaste,
  rebase,
  replay,
  shownCell,
  subcategoryOptions,
  summarize,
  toClipboard,
  YES_NO,
} from "./sheet-logic.ts";

const row = (id, extra = {}) => ({
  id, version: 3, code: 10, name: "DIPIRONA", manufacturer: "EMS", linked: false, category_id: null, price_family_id: null,
  pricing_group_id: null, commission_group_id: null, purchase_group_id: null, kind: "resale", kind_locked: false, unit: "UN", fraction_quantity: 1,
  sold_by_weight: false, uses_pmc: false, online_sale_blocked: false, own_ncm: null, own_cest: null, tax_origin: null, catalog_ncm: null,
  catalog_cest: null, catalog_tax_origin: null, barcode: "7891234567895", barcode_count: 1, price: 10, status: "active", stock: 2,
  ...extra,
});
const CAN = { manage: true, price: true, status: true, stock: true };
const lists = {
  categoryId: subcategoryOptions([
    { id: "d1", parent_id: null, level: 1, name: "MEDICAMENTOS" },
    { id: "c1", parent_id: "d1", level: 2, name: "GERAL" },
    { id: "s1", parent_id: "c1", level: 3, name: "ANALGÉSICOS" },
    { id: "s2", parent_id: "c1", level: 3, name: "OUTROS" },
    { id: "d2", parent_id: null, level: 1, name: "HIGIENE" },
    { id: "c2", parent_id: "d2", level: 2, name: "BANHO" },
    { id: "s3", parent_id: "c2", level: 3, name: "OUTROS" },
  ]),
  priceFamilyId: [{ value: "f1", label: "FAMÍLIA A" }, { value: "f2", label: "FAMILIA A" }],
  usesPmc: YES_NO,
  soldByWeight: YES_NO,
  onlineSaleBlocked: YES_NO,
  status: [{ value: "active", label: "Ativo" }, { value: "blocked", label: "Bloqueado" }],
  taxOrigin: [{ value: 0, label: "0 - Nacional", aliases: ["0", "Nacional"] }],
};
const column = (field) => COLUMN_BY_FIELD.get(field);
const parse = (field, text) => parseCell(column(field), text, lists);
const put = (edits, target, field, text, can = CAN) => applyCells(edits, [{ row: target, column: column(field), text }], lists, can);

test("número em português: vírgula decimal, ponto de milhar e casas demais", () => {
  assert.equal(parseDecimal("1.234,50", 2), 1234.5);
  assert.equal(parseDecimal("R$ 12,9", 2), 12.9);
  assert.equal(parseDecimal("12.90", 2), 12.9);
  assert.equal(parseDecimal(",5", 3), 0.5);
  assert.equal(parseDecimal("10,000", 2), 10);
  for (const bad of ["12,345", "1.234", "abc", "-1", "1,2,3", ","]) assert.equal(parseDecimal(bad, 2), null, bad);
});

test("cada tipo de célula lê o texto e explica o erro", () => {
  assert.deepEqual(parse("displayName", "  dipirona   sódica "), { value: "DIPIRONA SÓDICA" });
  assert.match(parse("displayName", " ").error, /não pode ficar vazio/);
  assert.match(parse("displayName", "x".repeat(201)).error, /200/);
  assert.deepEqual(parse("ownManufacturer", ""), { value: null });
  assert.deepEqual(parse("price", "1.234,5"), { value: 1234.5 });
  for (const bad of ["", "0", "abc", "1,999"]) assert.ok(parse("price", bad).error, bad);
  assert.deepEqual(parse("fractionQuantity", "0,125"), { value: 0.125 });
  assert.ok(parse("fractionQuantity", "0").error);
  assert.deepEqual(parse("ownNcm", "3004.90.99"), { value: "30049099" });
  assert.match(parse("ownNcm", "3004").error, /8 números/);
  assert.deepEqual(parse("ownCest", "13.001.00"), { value: "1300100" });
});

test("lista só aceita o que está cadastrado, sem acento nem maiúscula", () => {
  assert.deepEqual(parse("categoryId", "medicamentos > geral>analgesicos"), { value: "s1" });
  assert.deepEqual(parse("categoryId", "Analgesicos"), { value: "s1" });
  assert.match(parse("categoryId", "outros").error, /mais de um/);
  assert.deepEqual(parse("categoryId", "HIGIENE › BANHO › OUTROS"), { value: "s3" });
  assert.match(parse("categoryId", "Perfumes").error, /não está cadastrado/);
  // Dois nomes que só mudam o acento: o texto igual decide; sem ele, é ambíguo.
  assert.deepEqual(parse("priceFamilyId", "FAMÍLIA A"), { value: "f1" });
  assert.match(parse("priceFamilyId", "família a").error, /mais de um/);
  assert.deepEqual(parse("usesPmc", "s"), { value: true });
  assert.deepEqual(parse("usesPmc", "nao"), { value: false });
  assert.deepEqual(parse("taxOrigin", "0"), { value: 0 });
  assert.ok(parse("status", "").error);
});

test("travas: só consulta, permissão, Catálogo, tipo movimentado e inativo", () => {
  const reason = (field, extra, can) => lockReason(row("a", extra), column(field), { ...CAN, ...can });
  assert.ok(lockReason(row("a"), COLUMNS.find((c) => c.id === "code"), CAN));
  assert.equal(reason("displayName"), null);
  assert.ok(reason("displayName", {}, { manage: false }));
  assert.ok(reason("ownNcm", {}, { manage: false }));
  assert.ok(reason("price", {}, { price: false }));
  assert.ok(reason("status", {}, { status: false }));
  assert.equal(reason("usesPmc", {}, { manage: false }), null);
  assert.ok(reason("usesPmc", {}, { manage: false, price: false }));
  assert.match(reason("ownManufacturer", { linked: true }), /Catálogo/);
  assert.equal(reason("displayName", { linked: true }), null);
  assert.match(reason("kind", { kind_locked: true }), /não muda/);
  assert.match(reason("ownNcm", { catalog_ncm: "30049099" }), /Catálogo/);
  assert.equal(reason("taxOrigin", { catalog_tax_origin: 0 }), null);
  assert.match(reason("status", { status: "inactive" }), /Reativar/);
});

test("o que a célula mostra: alteração, valor do produto e valor do Catálogo", () => {
  const target = row("a", { catalog_ncm: "30049099", catalog_tax_origin: 0, barcode_count: 3, fraction_quantity: 0.5 });
  const shown = (id) => shownCell(target, COLUMNS.find((c) => c.id === id), NO_EDITS, lists);
  assert.deepEqual(shown("ncm"), { text: "30049099", inherited: true });
  assert.deepEqual(shown("origin"), { text: "0 - Nacional", inherited: true });
  assert.equal(shown("barcode").text, "7891234567895 +2");
  assert.equal(shown("price").text, "10,00");
  assert.equal(shown("fraction").text, "0,5");
  assert.equal(shown("pmc").text, "Não");
  assert.equal(shownCell(row("a", { stock: null }), COLUMNS.find((c) => c.id === "stock"), NO_EDITS, lists).text, "");
});

test("alterar, voltar ao valor de antes, desfazer e refazer", () => {
  const a = row("a");
  const one = put(NO_EDITS, a, "displayName", "novo nome");
  assert.equal(one.changed, 1);
  assert.equal(one.edits.cells.get(cellKey("a", "displayName")).text, "NOVO NOME");
  const two = put(one.edits, a, "price", "12,5");
  assert.equal(two.edits.cells.get("a|price").text, "12,50");
  // Digitar o valor original tira a célula das alteradas.
  const back = put(two.edits, a, "displayName", "dipirona");
  assert.deepEqual([...back.edits.cells.keys()], ["a|price"]);
  // O mesmo texto não vira passo.
  assert.equal(put(two.edits, a, "price", "12,50").changed, 0);
  assert.equal(put(two.edits, a, "price", "12,5").changed, 0);

  const undone = replay(replay(back.edits, "undo"), "undo");
  assert.deepEqual([...undone.cells.keys()], ["a|displayName"]);
  const redone = replay(undone, "redo");
  assert.equal(redone.cells.get("a|price").value, 12.5);
  assert.equal(replay(NO_EDITS, "undo"), NO_EDITS);
  // Mudança nova apaga o refazer.
  assert.equal(put(undone, a, "unit", "x").edits.redo.length, 0);
});

test("célula com erro guarda o texto e não vai para a API", () => {
  const bad = put(NO_EDITS, row("a"), "price", "dez");
  assert.equal(bad.invalid, 1);
  const edit = bad.edits.cells.get("a|price");
  assert.equal(edit.text, "dez");
  assert.ok(edit.error);
  assert.deepEqual(buildItems(bad.edits, new Map([["a", row("a")]])), []);
});

test("apagar o preço digitado num produto sem preço volta ao que era", () => {
  const free = row("a", { price: null });
  const typed = put(NO_EDITS, free, "price", "5").edits;
  assert.equal(put(typed, free, "price", "").edits.cells.size, 0);
  assert.equal(put(NO_EDITS, row("b"), "price", "").invalid, 1);
});

test("vários de uma vez: travadas são puladas, e tudo desfaz num passo só", () => {
  const free = row("a");
  const linked = row("b", { linked: true });
  const result = applyCells(NO_EDITS, [free, linked].map((r) => ({ row: r, column: column("ownManufacturer"), text: "novo" })), lists, CAN);
  assert.deepEqual([result.changed, result.locked], [1, 1]);
  assert.equal(replay(result.edits, "undo").cells.size, 0);
  // Colar o mesmo valor numa célula travada não conta como pulada.
  assert.equal(put(NO_EDITS, linked, "ownManufacturer", "EMS").locked, 0);
});

test("não deixa passar de 500 produtos alterados", () => {
  const inputs = (n) => Array.from({ length: n }, (_, i) => ({ row: row(`p${i}`), column: column("displayName"), text: "novo" }));
  const full = applyCells(NO_EDITS, inputs(MAX_PRODUCTS), lists, CAN);
  assert.equal(changedIds(full.edits).length, MAX_PRODUCTS);
  const refused = put(full.edits, row("outro"), "displayName", "novo");
  assert.equal(refused.refused, true);
  assert.equal(refused.edits, full.edits);
  // Outro campo de um produto que já está na conta ainda cabe.
  assert.equal(put(full.edits, row("p0"), "price", "5").refused, false);
});

test("texto do Excel: linhas, aspas e quebra de linha dentro da célula", () => {
  assert.deepEqual(parseClipboard("a\tb\r\nc\t\r\n"), [["a", "b"], ["c", ""]]);
  assert.deepEqual(parseClipboard('"um ""dois""\ntrês"\tx'), [['um "dois"\ntrês', "x"]]);
  assert.deepEqual(parseClipboard('5" tubo\ty'), [['5" tubo', "y"]]);
  assert.deepEqual(parseClipboard("\n"), [[""]]);
  const lines = [["a", 'b "c"'], ["", "d"]];
  assert.deepEqual(parseClipboard(toClipboard(lines)), lines);
});

test("colar: um valor preenche a seleção, bloco repete ou cola a partir do canto", () => {
  const one = planPaste([["x"]], { r1: 1, r2: 3, c1: 2, c2: 3 }, 10, 5);
  assert.deepEqual(one.range, { r1: 1, r2: 3, c1: 2, c2: 3 });
  assert.equal(one.at(3, 3), "x");
  const tiled = planPaste([["a"], ["b"]], { r1: 0, r2: 3, c1: 0, c2: 0 }, 10, 5);
  assert.deepEqual([0, 1, 2, 3].map((r) => tiled.at(r, 0)), ["a", "b", "a", "b"]);
  const corner = planPaste([["a", "b"], ["c"], ["d"]], { r1: 8, r2: 8, c1: 4, c2: 4 }, 10, 5);
  assert.deepEqual(corner.range, { r1: 8, r2: 9, c1: 4, c2: 4 });
  assert.equal(corner.dropped, 1);
  assert.equal(planPaste([["a", "b"], ["c"]], { r1: 0, r2: 0, c1: 0, c2: 0 }, 10, 5).at(1, 1), "");
  assert.equal(planPaste([["a"]], { r1: 0, r2: 0, c1: 0, c2: 0 }, 0, 5), null);
});

test("o que vai para a API: só o alterado, com a versão, o preço e o status que a tela mostrava", () => {
  const a = row("a");
  const b = row("b", { price: null, version: 7 });
  let edits = put(NO_EDITS, a, "displayName", "novo").edits;
  edits = put(edits, a, "ownManufacturer", "").edits;
  edits = put(edits, b, "price", "5").edits;
  edits = put(edits, b, "status", "bloqueado").edits;
  const rows = new Map([["a", a], ["b", b]]);
  assert.deepEqual(buildItems(edits, rows), [
    { id: "a", version: "3", changes: { displayName: "NOVO", ownManufacturer: null }, was: { price: 10, status: "active" } },
    { id: "b", version: "7", changes: { price: 5, status: "blocked" }, was: { price: null, status: "active" } },
  ]);
  const summary = summarize(edits, rows, lists);
  assert.equal(summary.products, 2);
  assert.deepEqual(summary.prices, [{ id: "b", name: "DIPIRONA", from: "Sem preço", to: "5,00" }]);
  assert.deepEqual(summary.statuses, [{ id: "b", name: "DIPIRONA", from: "Ativo", to: "Bloqueado" }]);
  assert.deepEqual(summary.columns.map((c) => c.label), ["Nome", "Fabricante", "Preço de venda", "Status da rede"]);
});

test("produto lido de novo: a edição continua, e a que ficou igual sai", () => {
  let edits = put(NO_EDITS, row("a"), "displayName", "novo").edits;
  edits = put(edits, row("a"), "price", "12").edits;
  const fresh = new Map([["a", row("a", { version: 4, price: 12 })]]);
  const next = rebase(edits, fresh);
  assert.deepEqual([...next.cells.keys()], ["a|displayName"]);
  assert.equal(buildItems(next, fresh)[0].version, "4");
});

test("descartar só alguns produtos dá para desfazer", () => {
  let edits = put(NO_EDITS, row("a"), "displayName", "novo").edits;
  edits = put(edits, row("b"), "displayName", "novo").edits;
  const next = discardProducts(edits, new Set(["a"]));
  assert.deepEqual(changedIds(next), ["b"]);
  assert.deepEqual(changedIds(replay(next, "undo")).sort(), ["a", "b"]);
  assert.equal(discardProducts(next, new Set(["x"])), next);
});

test("preferências guardadas: ignora o estragado, e o nome não some", () => {
  assert.deepEqual(parseSheetPrefs("{"), parseSheetPrefs(null));
  assert.deepEqual(parseSheetPrefs("null"), parseSheetPrefs(null));
  const prefs = parseSheetPrefs(JSON.stringify({ hidden: ["name", "ncm", "nada"], widths: { price: 5000, code: 10, nada: 90, unit: "x" } }));
  assert.deepEqual(prefs, { hidden: ["ncm"], widths: { price: 900, code: 50 }, rows: 0 });
  assert.equal(parseSheetPrefs(JSON.stringify({ rows: 100 })).rows, 100);
  assert.equal(parseSheetPrefs(JSON.stringify({ rows: 7 })).rows, 0);
});

test("todas as colunas editáveis leem o valor da linha", () => {
  for (const c of COLUMNS) if (c.field) assert.notEqual(baseValue(row("a"), c.field), undefined, c.id);
});

test("sugestão: só as vazias ou todas, e nunca para o nome nem para o que foi apagado", () => {
  const maker = COLUMNS.find((c) => c.id === "manufacturer");
  assert.equal(offerFor(COLUMNS.find((c) => c.id === "name"), "X"), null);
  assert.equal(offerFor(COLUMNS.find((c) => c.id === "stock"), "1"), null);
  assert.equal(offerFor(maker, ""), null);
  const offer = offerFor(maker, "NEO");
  const rows = [row("a"), row("b", { manufacturer: null }), row("c", { manufacturer: null })];
  assert.deepEqual(fillInputs(rows, offer, true, NO_EDITS, {}).map((i) => i.row.id), ["b", "c"]);
  assert.deepEqual(fillInputs(rows, offer, false, NO_EDITS, {}).map((i) => i.row.id), ["a", "b", "c"]);
  // A vazia que já ganhou valor na tela não conta mais.
  const all = { manage: true, price: true, status: true, stock: true, sales: true };
  const { edits } = applyCells(NO_EDITS, [{ row: rows[1], column: maker, text: "NEO" }], {}, all);
  assert.deepEqual(fillInputs(rows, offer, true, edits, {}).map((i) => i.row.id), ["c"]);
});

test("filtros: vai o nível mais fundo da árvore, e trocar o de cima solta os de baixo", () => {
  let filters = changeFilter(changeFilter(changeFilter(NO_FILTERS, "departamento", "d"), "categoria", "c"), "subcategoria", "s");
  const sort = { id: "name", desc: false };
  assert.equal(filterQuery(filters, sort), "departamento=s&ordem=name");
  filters = changeFilter(filters, "categoria", "c2");
  assert.equal(filterQuery(filters, sort), "departamento=c2&ordem=name");
  filters = changeFilter(filters, "departamento", "");
  assert.equal(filterQuery(filters, { id: "price", desc: true }), "ordem=price&desc=1");
});

test("filtros: vendido ou não e a ordem pelo vendido só valem com o período", () => {
  const sold = { id: "sold", desc: true };
  const filters = changeFilter(NO_FILTERS, "vendas", "sem");
  assert.equal(filterQuery(filters, sold), "ordem=name&desc=1");
  assert.equal(filterQuery({ ...filters, vendas_de: "2026-12-01" }, sold), "vendas_de=2026-12-01&vendas=sem&ordem=sold&desc=1");
  assert.equal(invertedPeriod(filters), null);
  assert.equal(invertedPeriod({ ...filters, vendas_de: "2026-12-02", vendas_ate: "2026-12-01" }), "vendas");
});

test("linhas na grade: pedaço da lista, sem passar do fim", () => {
  assert.deepEqual(gridWindow(63, 0, 5), { base: 0, count: 63, page: 0, pages: 1 });
  assert.deepEqual(gridWindow(63, 50, 1), { base: 50, count: 13, page: 1, pages: 2 });
  assert.deepEqual(gridWindow(63, 50, 9), { base: 50, count: 13, page: 1, pages: 2 });
  assert.deepEqual(gridWindow(0, 50, 0), { base: 0, count: 0, page: 0, pages: 1 });
});
