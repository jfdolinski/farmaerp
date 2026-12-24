import assert from "node:assert/strict";
import { test } from "node:test";
import {
  applyPick, buildFacets, filterKey, filterProblem, groupBySupplier, groupOrders, hasAdjustments, initialFilters, lineKey, NO_ADJUSTMENTS, packText, quantityOf, quantityProblem,
  requestFilters, requestTags, requestText, searchOptions, selectShown, suggestionCsv, suggestionSteps, supplierOf, visibleOptions,
} from "./logic.ts";

const one = { id: "s1", name: "Distribuidora Um", code: "UM-1", pack: 10, packs: 2, suggested: 20 };
const two = { id: "s2", name: "Atacado Alfa", code: "ALFA-1", pack: 12, packs: 2, suggested: 24 };
const line = (extra) => ({
  productId: "p1", branchId: "b1", branchName: "Centro", code: 10, name: "Dipirona", barcode: "789", curve: "A", stock: 10, incoming: 2, ordered: 0, drafted: 0,
  sold: 6, minimum: 15, maximum: 30, financing: 0, facing: 0, locked: false, decidedBy: "maximum", baseNeeded: 18, requested: 0, customerOrders: 0, notes: 0, requests: [], needed: 18,
  pack: 1, packs: 18, suggested: 18, suppliers: [two, one], supplierId: "s1", lastSupplierName: "Distribuidora Um", lastCost: 10.5,
  lastPurchaseAt: "2026-12-01T12:00:00Z", surplus: [], ...extra,
});
const bare = (extra) => line({ suppliers: [], supplierId: null, lastSupplierName: null, lastCost: null, ...extra });
const adjust = (extra) => ({ ...NO_ADJUSTMENTS, ...extra });
const branches = [{ id: "b1", name: "Centro", canOrder: true, canSeeSales: true }, { id: "b2", name: "Norte", canOrder: false, canSeeSales: false }];

test("filtros ao abrir: a filial do endereço ou a primeira, e 30 dias contando hoje", () => {
  assert.deepEqual(initialFilters(branches, "b2", "2026-12-23").branches, ["b2"]);
  const first = initialFilters(branches, "outra", "2026-12-23");
  assert.deepEqual(first.branches, ["b1"]);
  assert.deepEqual([first.basis, first.from, first.to], ["minimum", "2026-11-24", "2026-12-23"]);
  assert.deepEqual(initialFilters([], undefined, "2026-12-23").branches, []);
});

test("caixas: a pesquisa ignora acento e olha o caminho; selecionar mantém os já marcados", () => {
  const options = [{ id: "1", name: "Analgésicos", path: "Medicamentos" }, { id: "2", name: "Cabelos", path: "Perfumaria" }, { id: "3", name: "Vitaminas" }];
  assert.deepEqual(searchOptions(options, "ANALGESICOS").map((o) => o.id), ["1"]);
  assert.deepEqual(searchOptions(options, "perf cab").map((o) => o.id), ["2"]);
  assert.equal(searchOptions(options, "  ").length, 3);
  assert.deepEqual(selectShown(["3", "1"], searchOptions(options, "a")), ["3", "1", "2"]);
});

test("o que impede de ver a lista, e quando ela ainda vale", () => {
  const filters = initialFilters(branches, "b1", "2026-12-23");
  assert.equal(filterProblem(filters, branches), null);
  assert.equal(filterProblem({ ...filters, branches: [] }, branches), "Marque pelo menos uma filial.");
  assert.match(filterProblem({ ...filters, basis: "sales", branches: ["b1", "b2"] }, branches), /vendas de Norte/);
  assert.equal(filterProblem({ ...filters, branches: ["b1", "b2"] }, branches), null);
  const sales = { ...filters, basis: "sales" };
  assert.match(filterProblem({ ...sales, from: "2026-12-24" }, branches), /maior que a final/);
  assert.match(filterProblem({ ...sales, to: "" }, branches), /duas datas/);
  assert.notEqual(filterKey(sales), filterKey({ ...sales, from: "2026-12-01" }));
  // Fora da base das vendas as datas nem aparecem: não travam nem mudam a lista.
  assert.equal(filterProblem({ ...filters, to: "" }, branches), null);
  assert.equal(filterKey(filters), filterKey({ ...filters, from: "2026-12-01" }));
  assert.equal(filterKey({ ...filters, suppliers: ["x", "y"] }), filterKey({ ...filters, suppliers: ["y", "x"], q: " " }));
  assert.notEqual(filterKey(filters), filterKey({ ...filters, suppliers: ["x"] }));
});

const sub = (id, name, groupId, groupName, departmentId, departmentName) => ({ id, name, path: `${departmentName} › ${groupName}`, groupId, groupName, departmentId, departmentName });
const facetOptions = {
  branches,
  categories: [sub("dor", "Analgésicos", "g1", "Dor", "med", "Medicamentos"), sub("febre", "Antitérmicos", "g1", "Dor", "med", "Medicamentos"), sub("cabelo", "Xampu", "g2", "Cabelos", "perf", "Perfumaria")],
  manufacturers: [{ id: "ache", name: "Aché" }, { id: "loreal", name: "L'Oréal" }],
  commissionGroups: [{ id: "c1", name: "Comissão" }], pricingGroups: [], priceFamilies: [],
  purchaseGroups: [{ id: "g-ana", name: "Genéricos", responsible: "Ana", responsibleActive: true }, { id: "g-leo", name: "Outros", responsible: "Léo", responsibleActive: false }],
  suppliers: [{ id: "s1", name: "Um" }, { id: "s2", name: "Dois" }],
  combos: [[5, 0, 0, 0, null, null, [0, 1], [0, 6], 0], [3, 1, 0, null, null, null, [], [], 1], [2, 2, 1, null, null, null, [1], [2], null], [4, null, null, null, null, null, [], [], null]],
};

test("caixas: uma reduz as outras ao que existe junto", () => {
  const facets = buildFacets(facetOptions, ["b1"]);
  const filters = initialFilters(branches, "b1", "2026-12-23");
  const show = (marked) => visibleOptions(facets, { ...filters, ...marked });
  const ids = (rows) => rows.map((row) => `${row.id}:${row.products}`);
  assert.equal(show({}).products, 14);
  assert.deepEqual(ids(show({}).options.departments), ["med:8", "perf:2"]);
  assert.deepEqual(ids(show({}).options.categoryGroups), ["g2:2", "g1:8"]);
  const medicines = show({ departments: ["med"] });
  assert.equal(medicines.products, 8);
  // A própria caixa continua com todos os departamentos; as outras, só com o que tem no marcado.
  assert.deepEqual(ids(medicines.options.departments), ["med:8", "perf:2"]);
  assert.deepEqual(ids(medicines.options.categories), ["dor:5", "febre:3"]);
  assert.deepEqual(ids(medicines.options.manufacturers), ["ache:8"]);
  assert.deepEqual(ids(medicines.options.suppliers), ["s1:5", "s2:5"]);
  assert.deepEqual(ids(show({ departments: ["med"], suppliers: ["s2"] }).options.categories), ["dor:5"]);
  // Marcado que deixou de existir junto fica à vista, com zero, para poder desmarcar.
  assert.deepEqual(ids(show({ categoryGroups: ["g2"], commissionGroups: ["c1"] }).options.manufacturers), []);
  assert.deepEqual(ids(show({ categoryGroups: ["g2"], commissionGroups: ["c1"] }).options.commissionGroups), ["c1:0"]);
});

test("curva ABC: a das filiais marcadas, reduzindo as outras caixas", () => {
  const filters = initialFilters(branches, "b1", "2026-12-23");
  const show = (marked, extra = {}) => visibleOptions(buildFacets(facetOptions, marked), { ...filters, branches: marked, ...extra });
  const ids = (rows) => rows.map((row) => `${row.id}:${row.products}`);
  assert.deepEqual(ids(show(["b1"]).options.curves), ["A:5", "C:2", "none:7"]);
  assert.deepEqual(ids(show(["b2"]).options.curves), ["C:5", "none:9"]);
  // Duas filiais: o produto aparece nas curvas das duas.
  assert.deepEqual(ids(show(["b1", "b2"]).options.curves), ["A:5", "C:7", "none:9"]);
  const a = show(["b1"], { curves: ["A"] });
  assert.equal(a.products, 5);
  assert.deepEqual(ids(a.options.departments), ["med:5"]);
  assert.deepEqual(requestFilters({ ...filters, curves: ["A", "none"], ignoreNegative: true }, facetOptions, "2026-12-23").curves, ["A", "none"]);
  assert.notEqual(filterKey(filters), filterKey({ ...filters, ignoreNegative: true }));
});

test("grupo de compra: mostra o responsável, acha por ele e reduz as outras caixas", () => {
  const filters = initialFilters(branches, "b1", "2026-12-23");
  const facets = buildFacets(facetOptions, ["b1"]);
  const { options } = visibleOptions(facets, filters);
  assert.deepEqual(options.purchaseGroups.map((row) => [row.id, row.products, row.path]), [["g-ana", 5, "Responsável: Ana"], ["g-leo", 3, "Responsável: Léo (inativo)"]]);
  assert.deepEqual(searchOptions(options.purchaseGroups, "leo").map((row) => row.id), ["g-leo"]);
  assert.deepEqual(visibleOptions(facets, { ...filters, purchaseGroups: ["g-ana"] }).options.categories.map((row) => row.id), ["dor"]);
  assert.deepEqual(requestFilters({ ...filters, purchaseGroups: ["g-ana"] }, facetOptions, "2026-12-23").purchaseGroups, ["g-ana"]);
});

test("conta com o negativo desconsiderado: mostra que contou como zero", () => {
  const row = line({ stock: -8, incoming: 0, minimum: 2, maximum: 5, baseNeeded: 5, needed: 5 });
  const steps = suggestionSteps(row, "minimum", undefined, true);
  assert.equal(steps[0].formula, "0 em estoque (-8 conta como zero) + 0 a caminho = 0");
  assert.equal(steps.find((step) => step.label === "Quanto falta").formula, "5 − 0 = 5");
  assert.equal(suggestionSteps(row, "minimum")[0].formula, "-8 em estoque + 0 a caminho = -8");
});

test("caixas: trocar o departamento desmarca o que era do outro", () => {
  const facets = buildFacets(facetOptions, ["b1"]);
  const filters = { ...initialFilters(branches, "b1", "2026-12-23"), departments: ["med"], categories: ["dor"], manufacturers: ["ache"], suppliers: ["s1", "s2"] };
  const moved = applyPick(facets, filters, "departments", ["perf"]);
  assert.deepEqual([moved.departments, moved.categories, moved.manufacturers, moved.suppliers], [["perf"], [], [], ["s2"]]);
  assert.deepEqual(applyPick(facets, filters, "departments", []).categories, ["dor"]);
});

test("pedido para a API: departamento e categoria viram subcategorias, e as datas só valem nas vendas", () => {
  const filters = { ...initialFilters(branches, "b1", "2026-12-23"), from: "2026-12-23" };
  const sent = requestFilters({ ...filters, departments: ["med"] }, facetOptions, "2026-12-23");
  assert.deepEqual(sent.categories, ["dor", "febre"]);
  assert.equal("departments" in sent || "categoryGroups" in sent, false);
  assert.deepEqual([sent.from, sent.to], ["2026-11-24", "2026-12-23"]);
  assert.deepEqual(requestFilters({ ...filters, categoryGroups: ["g1"], categories: ["febre"] }, facetOptions, "2026-12-23").categories, ["febre"]);
  assert.deepEqual(requestFilters(filters, facetOptions, "2026-12-23").categories, []);
  assert.equal(requestFilters({ ...filters, basis: "sales" }, facetOptions, "2026-12-23").from, "2026-12-23");
});

test("quantidade: a digitada quando serve; senão a sugerida do fornecedor escolhido", () => {
  const key = lineKey(line());
  assert.equal(quantityOf(line(), NO_ADJUSTMENTS), 20);
  assert.equal(quantityOf(line(), adjust({ quantities: { [key]: " 2,5 " } })), 2.5);
  assert.equal(quantityOf(line(), adjust({ quantities: { [key]: "abc" } })), 20);
  // Trocar o fornecedor muda a embalagem; a quantidade digitada fica.
  assert.equal(quantityOf(line(), adjust({ suppliers: { [key]: "s2" } })), 24);
  assert.equal(quantityOf(line(), adjust({ suppliers: { [key]: "s2" }, quantities: { [key]: "7" } })), 7);
  assert.equal(supplierOf(line({ supplierId: null }), NO_ADJUSTMENTS), null);
  assert.equal(quantityOf(line({ supplierId: null }), NO_ADJUSTMENTS), 18);
  assert.equal(quantityProblem("abc"), "Informe a quantidade em unidades, com até três casas.");
  assert.equal(quantityProblem("12,5"), null);
  assert.equal(quantityProblem(undefined), null);
  assert.equal(hasAdjustments(adjust({ quantities: { [key]: "" }, removed: { [key]: false } })), false);
  assert.equal(hasAdjustments(adjust({ removed: { [key]: true } })), true);
  // Pedido gravado: o ajuste da linha não se perde mais.
  assert.equal(hasAdjustments(adjust({ quantities: { [key]: "3" } }), { [key]: true }), false);
});

test("pedidos: por fornecedor e um por filial, sem misturar o mesmo produto de duas filiais", () => {
  const lines = [
    bare({ productId: "p0", suggested: 5 }), line({ branchId: "b2", branchName: "Norte" }), line(),
    line({ productId: "p2", supplierId: "s2", lastCost: 1.111 }), line({ productId: "p3" }), line({ productId: "p4", needed: 0, suppliers: [], supplierId: null, suggested: 0 }),
  ];
  const adjustments = adjust({ quantities: { "b2:p1": "30" }, removed: { "b1:p3": true } });
  const groups = groupBySupplier(lines, adjustments);
  assert.deepEqual(groups.map((group) => group.name), ["Atacado Alfa", "Distribuidora Um", "Sem fornecedor"]);
  assert.deepEqual(groupOrders(groups[1], adjustments), [
    { branchId: "b1", items: [{ productId: "p1", quantity: 20 }] },
    { branchId: "b2", items: [{ productId: "p1", quantity: 30 }] },
  ]);
  assert.equal(groups[1].total, 525);
  assert.equal(groups[0].total, 26.66);
  assert.equal(groups[2].withoutCost, 1);
  // Zero digitado tira do pedido; quantidade digitada em quem veio com zero inclui.
  assert.equal(groupBySupplier([line()], adjust({ quantities: { "b1:p1": "0" } })).length, 0);
  assert.equal(groupBySupplier([lines[5]], adjust({ quantities: { "b1:p4": "3" } })).length, 1);
});

test("a conta por extenso muda com a base", () => {
  assert.equal(packText(20, 10), "2 cx de 10 (20 un)");
  assert.equal(packText(25, 10), "25 un (fora da caixa de 10)");
  const minimum = suggestionSteps(line(), "minimum", one);
  assert.equal(minimum[0].formula, "10 em estoque + 2 a caminho (nota em conferência) = 12");
  assert.match(minimum[1].formula, /^Máximo: 30 \(mínimo 15, máximo 30, faceamento 0 e financiamento 0\)$/);
  assert.equal(minimum[2].formula, "12 está no mínimo (15) ou abaixo dele");
  assert.equal(minimum[3].formula, "30 − 12 = 18");
  assert.match(minimum[4].formula, /18 ÷ 10 por caixa → 2 cx = 20 un/);
  assert.match(suggestionSteps(line({ locked: true }), "minimum")[1].formula, /travados à mão/);
  assert.equal(suggestionSteps(line(), "maximum")[2].formula, "12 está abaixo de 30");
  const facing = suggestionSteps(line({ stock: 1, incoming: 0, minimum: 2, maximum: 5, facing: 6, decidedBy: "facing", baseNeeded: 5, needed: 5 }), "minimum");
  assert.match(facing[1].formula, /^Faceamento: 6 /);
  assert.equal(facing[2].formula, "1 está no faceamento (6) ou abaixo dele");
  assert.equal(facing[3].formula, "6 − 1 = 5");
  const zero = suggestionSteps(line({ stock: -8, incoming: 0, minimum: 0, maximum: 0, decidedBy: "stock", baseNeeded: 8, needed: 8 }), "minimum");
  assert.deepEqual(zero[1], { label: "Estoque negativo", formula: "Faltam 8 para o estoque voltar a zero" });
  const sales = suggestionSteps(line({ sold: 40, decidedBy: "sold", baseNeeded: 28, needed: 28, suggested: 28 }), "sales");
  assert.equal(sales[1].formula, "40 vendidos no período − 12 = 28");
  assert.match(sales[2].formula, /Comprado por unidade: 28 un/);
  const negative = suggestionSteps(line({ stock: -3, incoming: 0, sold: 5, decidedBy: "sold", baseNeeded: 5, needed: 5, suggested: 5 }), "sales");
  assert.equal(negative[1].formula, "5 vendidos no período − 0 (estoque negativo conta como zero) = 5");
  assert.match(suggestionSteps(line({ decidedBy: null, baseNeeded: 0, needed: 0 }), "sales")[1].formula, /Vendeu 6: o disponível já cobre/);
  assert.match(suggestionSteps(line({ ordered: 2 }), "all")[0].formula, /pedido enviado/);
  const plain = suggestionSteps(line({ minimum: 0, maximum: 0, decidedBy: null, baseNeeded: 0, needed: 0 }), "all");
  assert.match(plain[1].formula, /^Não compraria agora \(mínimo 0/);
  assert.equal(plain.at(-1).label, "Quantidade");
  assert.equal(suggestionSteps(line({ decidedBy: null, baseNeeded: 0, needed: 0, notes: 1 }), "minimum").at(-1).label, "Anotado pela loja");
  assert.equal(suggestionSteps(line({ requested: 4, customerOrders: 1, needed: 22 }), "minimum")[4].formula, "18 + 4 encomendado = 22");
});

test("encomenda e anotação: selos e texto", () => {
  assert.deepEqual(requestTags(line({ customerOrders: 1, notes: 2 })), ["Encomenda", "Anotado"]);
  assert.equal(requestText({ kind: "customer_order", quantity: 3, customerName: "Maria", note: "Retira sexta", requestedBy: "Ana", createdAt: "" }),
    'Encomenda de 3 un para Maria, lançada por Ana: "Retira sexta"');
  assert.equal(requestText({ kind: "note", quantity: null, customerName: null, note: null, requestedBy: "Ana", createdAt: "" }), "Anotação, lançada por Ana");
});

test("planilha: com a filial, vírgula decimal e aspas quando precisa", () => {
  const lines = [line({ name: 'Dipirona "500"; 20 cp', customerOrders: 1 }), bare({ productId: "p0", suggested: 5 })];
  const csv = suggestionCsv(groupBySupplier(lines, NO_ADJUSTMENTS), NO_ADJUSTMENTS);
  const rows = csv.replace("\ufeff", "").trim().split("\r\n");
  assert.ok(csv.startsWith("\ufeff"));
  assert.ok(rows[0].startsWith("Fornecedor;Filial;Código;"));
  assert.equal(rows[1], 'Distribuidora Um;Centro;10;UM-1;789;"Dipirona ""500""; 20 cp";2;10;20;10,5;210;Encomenda de cliente');
  assert.equal(rows[2], "Sem fornecedor;Centro;10;;789;Dipirona;;1;5;;;");
});
