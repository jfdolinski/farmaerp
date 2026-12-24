// Contas da tela de sugestão de compra, separadas para poderem ser testadas.
// A lista vem do banco; aqui ficam os filtros, o ajuste manual, os totais, a conta por extenso e a planilha.

const fold = (value: string) => value.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase();

function decimal(value: number, digits = 3): string {
  return value.toLocaleString("pt-BR", { minimumFractionDigits: 0, maximumFractionDigits: digits });
}

export const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

export type Basis = "minimum" | "maximum" | "sales" | "all";
export const BASES: { id: Basis; label: string; hint: string }[] = [
  { id: "minimum", label: "Abaixo do mínimo", hint: "Quem está no mínimo (ou no faceamento) ou abaixo dele, até o maior valor." },
  { id: "maximum", label: "Abaixo do máximo", hint: "Quem está abaixo do maior entre máximo, faceamento e financiamento." },
  { id: "sales", label: "Vendas no período", hint: "O que vendeu no período, menos o estoque e o que já está a caminho." },
  { id: "all", label: "Todos os produtos", hint: "Todos os ativos na filial. Só sugere quantidade para quem está no mínimo; o resto você digita." },
];

/** Um item de uma caixa de filtro. `path` diferencia nomes iguais (o departamento da subcategoria). */
export interface Option {
  id: string;
  name: string;
  products?: number;
  path?: string | null;
}

export interface BranchOption extends Option {
  canOrder: boolean;
  canSeeSales: boolean;
}

/** As caixas de filtro, na ordem da tela (a filial é à parte: não reduz as outras). */
export const PICKS = ["curves", "purchaseGroups", "departments", "categoryGroups", "categories", "manufacturers", "commissionGroups", "pricingGroups", "priceFamilies", "suppliers"] as const;
export type PickField = (typeof PICKS)[number];

/** A subcategoria, com a categoria e o departamento dela. */
export interface CategoryOption extends Option {
  groupId: string | null;
  groupName: string | null;
  departmentId: string | null;
  departmentName: string | null;
}

/** As curvas, na ordem da caixa. "none" são os produtos sem curva na filial. */
export const CURVES: Option[] = [
  { id: "A", name: "Curva A" }, { id: "B", name: "Curva B" }, { id: "C", name: "Curva C" }, { id: "D", name: "Curva D" }, { id: "none", name: "Sem curva" },
];

/**
 * [produtos, subcategoria, fabricante, comissão, precificação, família, [fornecedores], [curvas], grupo de compra]:
 * posições nas listas. Cada curva é a posição da filial × 4 + a posição da letra; filial que não aparece está sem curva.
 */
export type Combo = [number, number | null, number | null, number | null, number | null, number | null, number[], number[], number | null];

/** O grupo de compra, com o usuário responsável por ele. */
export interface PurchaseGroupOption extends Option {
  responsible: string;
  responsibleActive: boolean;
}

/** O responsável como a tela mostra; avisa quando o usuário foi desativado. */
export const responsibleText = (group: PurchaseGroupOption) => `${group.responsible}${group.responsibleActive ? "" : " (inativo)"}`;

export interface SuggestionOptions {
  branches: BranchOption[];
  categories: CategoryOption[];
  manufacturers: Option[];
  commissionGroups: Option[];
  pricingGroups: Option[];
  priceFamilies: Option[];
  purchaseGroups: PurchaseGroupOption[];
  suppliers: Option[];
  combos: Combo[];
}

export interface Filters extends Record<PickField, string[]> {
  branches: string[];
  basis: Basis;
  from: string;
  to: string;
  q: string;
  /** O estoque negativo conta como zero na conta. */
  ignoreNegative: boolean;
}

/** O período de sempre: 30 dias contando hoje. */
export function defaultPeriod(today: string): { from: string; to: string } {
  const from = new Date(`${today}T00:00:00Z`);
  from.setUTCDate(from.getUTCDate() - 29);
  return { from: from.toISOString().slice(0, 10), to: today };
}

/** Nada marcado em nenhuma caixa. */
export const NO_PICKS = Object.fromEntries(PICKS.map((pick) => [pick, [] as string[]])) as Record<PickField, string[]>;

/** Os filtros ao abrir: a filial do endereço (ou a primeira), abaixo do mínimo e os últimos 30 dias. */
export function initialFilters(branches: Option[], requested: string | undefined, today: string): Filters {
  const branch = branches.find((row) => row.id === requested) ?? branches[0];
  return {
    branches: branch ? [branch.id] : [], basis: "minimum", ...defaultPeriod(today), q: "", ignoreNegative: false, ...NO_PICKS,
  };
}

/** Uma combinação com os ids de cada caixa (vazio quando o produto não tem aquele cadastro). */
interface Facet {
  products: number;
  ids: Record<PickField, string[]>;
}

export interface Facets {
  options: Record<PickField, Option[]>;
  rows: Facet[];
}

/**
 * Prepara as caixas: departamento e categoria saem das subcategorias, e cada combinação ganha os ids. A
 * curva é a das filiais marcadas: o mesmo produto pode ser A numa e C em outra.
 */
export function buildFacets(options: SuggestionOptions, branches: string[]): Facets {
  const positions = options.branches.flatMap((row, position) => (branches.includes(row.id) ? [position] : []));
  const curvesOf = (codes: number[]) => {
    const letters = new Map(codes.map((code) => [Math.floor(code / 4), CURVES[code % 4].id]));
    return [...new Set(positions.map((position) => letters.get(position) ?? "none"))];
  };
  const uniq = (rows: Option[]) => [...new Map(rows.map((row) => [row.id, row])).values()].sort((a, b) => a.name.localeCompare(b.name, "pt-BR") || a.id.localeCompare(b.id));
  const departments = uniq(options.categories.flatMap((row) => (row.departmentId ? [{ id: row.departmentId, name: row.departmentName ?? "" }] : [])));
  const categoryGroups = uniq(options.categories.flatMap((row) => (row.groupId ? [{ id: row.groupId, name: row.groupName ?? "", path: row.departmentName }] : [])));
  const at = (list: Option[], position: number | null) => (position === null || !list[position] ? [] : [list[position].id]);
  const rows = options.combos.map(([products, category, manufacturer, commission, pricing, family, suppliers, curves, purchase]): Facet => {
    const sub = category === null ? undefined : options.categories[category];
    return {
      products,
      ids: {
        curves: curvesOf(curves), purchaseGroups: at(options.purchaseGroups, purchase), departments: sub?.departmentId ? [sub.departmentId] : [], categoryGroups: sub?.groupId ? [sub.groupId] : [], categories: sub ? [sub.id] : [],
        manufacturers: at(options.manufacturers, manufacturer), commissionGroups: at(options.commissionGroups, commission),
        pricingGroups: at(options.pricingGroups, pricing), priceFamilies: at(options.priceFamilies, family),
        suppliers: suppliers.flatMap((position) => at(options.suppliers, position)),
      },
    };
  });
  return {
    options: {
      curves: CURVES, purchaseGroups: options.purchaseGroups.map((row) => ({ ...row, path: `Responsável: ${responsibleText(row)}` })), departments, categoryGroups, categories: options.categories, manufacturers: options.manufacturers, commissionGroups: options.commissionGroups,
      pricingGroups: options.pricingGroups, priceFamilies: options.priceFamilies, suppliers: options.suppliers,
    },
    rows,
  };
}

/**
 * O que cada caixa mostra, com quantos produtos: só o que existe junto com o marcado nas OUTRAS caixas.
 * O já marcado continua à vista, para poder desmarcar. `products` é quantos produtos servem a todas.
 */
export function visibleOptions(facets: Facets, filters: Filters): { products: number; options: Record<PickField, Option[]> } {
  const marked = PICKS.map((pick) => new Set(filters[pick]));
  const counts = PICKS.map(() => new Map<string, number>());
  let products = 0;
  for (const row of facets.rows) {
    // Falhou em duas caixas: não conta para nenhuma. Falhou em uma: conta só para ela.
    let failed = -1;
    let fails = 0;
    for (let i = 0; i < PICKS.length && fails < 2; i += 1) {
      if (marked[i].size > 0 && !row.ids[PICKS[i]].some((id) => marked[i].has(id))) {
        failed = i;
        fails += 1;
      }
    }
    if (fails > 1) continue;
    if (fails === 0) products += row.products;
    for (let i = 0; i < PICKS.length; i += 1) {
      if (fails === 1 && i !== failed) continue;
      for (const id of row.ids[PICKS[i]]) counts[i].set(id, (counts[i].get(id) ?? 0) + row.products);
    }
  }
  const options = Object.fromEntries(PICKS.map((pick, i) => [
    pick,
    facets.options[pick].filter((option) => counts[i].has(option.id) || marked[i].has(option.id)).map((option) => ({ ...option, products: counts[i].get(option.id) ?? 0 })),
  ])) as Record<PickField, Option[]>;
  return { products, options };
}

/** Marca uma caixa e desmarca nas outras o que não existe junto com ela (trocou o departamento, saem as categorias do outro). */
export function applyPick(facets: Facets, filters: Filters, field: PickField, picked: string[]): Filters {
  const next: Filters = { ...filters, [field]: picked };
  if (picked.length === 0) return next;
  const marked = new Set(picked);
  const together = facets.rows.filter((row) => row.ids[field].some((id) => marked.has(id)));
  for (const pick of PICKS) {
    if (pick === field || next[pick].length === 0) continue;
    const known = new Set(together.flatMap((row) => row.ids[pick]));
    next[pick] = next[pick].filter((id) => known.has(id));
  }
  return next;
}

/** Os filtros como a API recebe: departamento e categoria viram as subcategorias deles, e as datas só valem na base das vendas. */
export function requestFilters(filters: Filters, options: SuggestionOptions, today: string) {
  const { departments, categoryGroups, ...rest } = filters;
  const inside = (list: string[], id: string | null) => list.length === 0 || (id !== null && list.includes(id));
  const categories =
    departments.length === 0 && categoryGroups.length === 0
      ? filters.categories
      : options.categories.filter((row) => inside(departments, row.departmentId) && inside(categoryGroups, row.groupId) && inside(filters.categories, row.id)).map((row) => row.id);
  return { ...rest, ...(filters.basis === "sales" ? {} : defaultPeriod(today)), categories };
}
export type RequestFilters = ReturnType<typeof requestFilters>;

/** Os itens da caixa que a pesquisa mostra, sem diferenciar acento nem maiúscula. */
export function searchOptions<T extends Option>(options: T[], query: string): T[] {
  const words = fold(query).split(/\s+/).filter(Boolean);
  if (words.length === 0) return options;
  return options.filter((option) => {
    const text = fold(`${option.name} ${option.path ?? ""}`);
    return words.every((word) => text.includes(word));
  });
}

/** Marca os itens mostrados sem desmarcar os outros. */
export function selectShown(picked: string[], shown: Option[]): string[] {
  return [...new Set([...picked, ...shown.map((option) => option.id)])];
}

/** O que impede de ver a lista com estes filtros; null quando está tudo certo. */
export function filterProblem(filters: Filters, branches: BranchOption[]): string | null {
  if (filters.branches.length === 0) return "Marque pelo menos uma filial.";
  if (filters.basis === "sales") {
    const hidden = branches.filter((row) => filters.branches.includes(row.id) && !row.canSeeSales).map((row) => row.name);
    if (hidden.length > 0) return `Você não vê as vendas de ${hidden.join(", ")}. Desmarque ou escolha outra base.`;
  }
  if (filters.basis !== "sales") return null;
  if (!filters.from || !filters.to) return "Informe as duas datas do período.";
  if (filters.from > filters.to) return "A data inicial do período é maior que a final.";
  return null;
}

/** Os mesmos filtros, na mesma ordem: diz se a lista carregada ainda vale. */
export function filterKey(filters: Filters): string {
  const sorted = Object.fromEntries(PICKS.map((pick) => [pick, [...filters[pick]].sort()]));
  return JSON.stringify([[...filters.branches].sort(), filters.basis, ...(filters.basis === "sales" ? [filters.from, filters.to] : []), filters.q.trim(), filters.ignoreNegative, sorted]);
}

/** Um fornecedor que serve para a linha, com a embalagem e a quantidade dele. */
export interface LineSupplier {
  id: string;
  name: string;
  code: string | null;
  pack: number;
  packs: number;
  suggested: number;
}

/** De onde veio a quantidade: a coluna que a tela destaca. */
export type DecidedBy = "maximum" | "facing" | "financing" | "sold" | "stock";
export const DECIDED_LABELS: Record<DecidedBy, string> = {
  maximum: "Máximo", facing: "Faceamento", financing: "Financiamento", sold: "Vendido", stock: "Estoque negativo",
};

/** Um produto em uma filial. */
export interface SuggestionLine {
  productId: string;
  branchId: string;
  branchName: string;
  code: number;
  name: string;
  barcode: string | null;
  /** Subcategoria; o departamento e a categoria saem dela. */
  categoryId: string | null;
  purchaseGroupId: string | null;
  manufacturer: string | null;
  curve: string | null;
  stock: number;
  incoming: number;
  /** Parte do a caminho que é saldo de pedido de compra enviado. */
  ordered: number;
  /** Quanto do produto já está em rascunho de pedido (não conta como a caminho). */
  drafted: number;
  /** Vendido no período; vazio para quem não vê as vendas da filial. */
  sold: number | null;
  /** Zero quando a filial não tem mínimo e máximo calculados. */
  minimum: number;
  maximum: number;
  /** Quantidade que se quer ter pela condição do fornecedor. */
  financing: number;
  /** Quantidade para a prateleira não ficar vazia. */
  facing: number;
  locked: boolean;
  /** O valor que decidiu a quantidade; vazio quando a conta não pede compra. */
  decidedBy: DecidedBy | null;
  /** O que falta pela base escolhida, sem as encomendas. */
  baseNeeded: number;
  /** Quantidade encomendada por clientes, aguardando compra. */
  requested: number;
  customerOrders: number;
  notes: number;
  requests: SuggestionRequest[];
  needed: number;
  /** Embalagem e quantidade sem fornecedor escolhido. */
  pack: number;
  packs: number;
  suggested: number;
  suppliers: LineSupplier[];
  /** O fornecedor que já vem escolhido. */
  supplierId: string | null;
  lastSupplierName: string | null;
  lastCost: number | null;
  lastPurchaseAt: string | null;
  surplus: { branchId: string; branchName: string; quantity: number }[];
}

/** Encomenda de cliente ou anotação de compra que aguarda compra. */
export interface SuggestionRequest {
  id: string;
  kind: "note" | "customer_order";
  quantity: number | null;
  customerName: string | null;
  note: string | null;
  requestedBy: string | null;
  createdAt: string;
}

export interface Suggestion {
  basis: Basis;
  from: string;
  to: string;
  ignoreNegative: boolean;
  /** Linhas e produtos que os filtros acharam; a tela recebe no máximo 1.000 linhas. */
  total: number;
  products: number;
  lines: SuggestionLine[];
}

/** O que a pessoa mudou na conferência, por linha: quantidade ("" = a sugerida), fornecedor e os tirados. */
export interface Adjustments {
  quantities: Record<string, string>;
  suppliers: Record<string, string>;
  removed: Record<string, boolean>;
}
export const NO_ADJUSTMENTS: Adjustments = { quantities: {}, suppliers: {}, removed: {} };

/** Há ajuste que se perderia? O das linhas com pedido já gravado (`ordered`) não conta. */
export function hasAdjustments(adjustments: Adjustments, ordered: Record<string, true> = {}): boolean {
  const some = <T>(values: Record<string, T>, test: (value: T) => boolean) => Object.entries(values).some(([key, value]) => !ordered[key] && test(value));
  return some(adjustments.quantities, (value) => value.trim() !== "") || some(adjustments.suppliers, () => true) || some(adjustments.removed, Boolean);
}

/** A linha é o produto na filial: o mesmo produto em duas filiais tem quantidades separadas. */
export const lineKey = (line: { productId: string; branchId: string }) => `${line.branchId}:${line.productId}`;

/** O fornecedor da linha: o trocado na tela ou o que veio escolhido; null quando não tem. */
export function supplierOf(line: SuggestionLine, adjustments: Adjustments): LineSupplier | null {
  const id = adjustments.suppliers[lineKey(line)] ?? line.supplierId;
  return line.suppliers.find((supplier) => supplier.id === id) ?? null;
}

/** A embalagem e a quantidade sugerida, que mudam com o fornecedor. */
export const packOf = (line: SuggestionLine, adjustments: Adjustments): { pack: number; packs: number; suggested: number } =>
  supplierOf(line, adjustments) ?? line;

/** A quantidade que vale para a linha: a digitada, se for um número válido; senão a sugerida. */
export function quantityOf(line: SuggestionLine, adjustments: Adjustments): number {
  const suggested = packOf(line, adjustments).suggested;
  const typed = adjustments.quantities[lineKey(line)]?.trim().replace(",", ".");
  if (typed === undefined || typed === "") return suggested;
  return /^\d{1,7}(\.\d{1,3})?$/.test(typed) ? Number(typed) : suggested;
}

/** A quantidade digitada não serve: devolve o aviso; serve ou está vazia: null. */
export function quantityProblem(typed: string | undefined): string | null {
  const text = typed?.trim().replace(",", ".") ?? "";
  if (text === "" || /^\d{1,7}(\.\d{1,3})?$/.test(text)) return null;
  return "Informe a quantidade em unidades, com até três casas.";
}

export const lineTotal = (line: SuggestionLine, quantity: number) =>
  line.lastCost === null ? null : Math.round(quantity * line.lastCost * 100) / 100;

export interface BranchOrder {
  branchId: string;
  branchName: string;
  lines: SuggestionLine[];
  units: number;
  total: number;
}

export interface SupplierGroup {
  key: string;
  supplierId: string | null;
  name: string;
  lines: SuggestionLine[];
  orders: BranchOrder[];
  total: number;
  withoutCost: number;
}

/** O que vai ser comprado, por fornecedor ("Sem fornecedor" no fim) e, em cada um, um pedido por filial. */
export function groupBySupplier(lines: SuggestionLine[], adjustments: Adjustments): SupplierGroup[] {
  const groups = new Map<string, SupplierGroup>();
  for (const line of lines) {
    if (adjustments.removed[lineKey(line)]) continue;
    const quantity = quantityOf(line, adjustments);
    if (quantity <= 0) continue;
    const supplier = supplierOf(line, adjustments);
    const key = supplier?.id ?? "none";
    const group = groups.get(key) ?? { key, supplierId: supplier?.id ?? null, name: supplier?.name ?? "Sem fornecedor", lines: [], orders: [], total: 0, withoutCost: 0 };
    let order = group.orders.find((row) => row.branchId === line.branchId);
    if (!order) {
      order = { branchId: line.branchId, branchName: line.branchName, lines: [], units: 0, total: 0 };
      group.orders.push(order);
    }
    const total = lineTotal(line, quantity);
    group.lines.push(line);
    order.lines.push(line);
    order.units += quantity;
    order.total += total ?? 0;
    group.total += total ?? 0;
    if (total === null) group.withoutCost += 1;
    groups.set(key, group);
  }
  for (const group of groups.values()) group.orders.sort((left, right) => left.branchName.localeCompare(right.branchName, "pt-BR"));
  return [...groups.values()].sort((left, right) =>
    left.supplierId === null ? 1 : right.supplierId === null ? -1 : left.name.localeCompare(right.name, "pt-BR"));
}

/** Os pedidos do fornecedor, um por filial, com as quantidades já ajustadas. */
export function groupOrders(group: SupplierGroup, adjustments: Adjustments): { branchId: string; items: { productId: string; quantity: number }[] }[] {
  return group.orders.map((order) => ({
    branchId: order.branchId,
    items: order.lines.map((line) => ({ productId: line.productId, quantity: quantityOf(line, adjustments) })),
  }));
}

/** "2 cx de 10 (20 un)" ou "5 un" quando a embalagem é de 1. */
export function packText(quantity: number, pack: number): string {
  if (pack === 1) return `${decimal(quantity)} un`;
  const packs = quantity / pack;
  return Number.isInteger(packs) ? `${decimal(packs)} cx de ${decimal(pack)} (${decimal(quantity)} un)` : `${decimal(quantity)} un (fora da caixa de ${decimal(pack)})`;
}

/** De onde vem o a caminho: pedidos enviados, notas em conferência ou os dois. */
function incomingNote(product: SuggestionLine): string {
  if (product.incoming === 0) return "";
  if (product.ordered === 0) return " (nota em conferência)";
  if (product.ordered >= product.incoming) return " (pedido enviado)";
  return ` (${decimal(product.ordered)} de pedido enviado, o resto de nota em conferência)`;
}

/** "Encomenda" e "Anotado": os selos do produto para o comprador. */
export function requestTags(product: Pick<SuggestionLine, "customerOrders" | "notes">): string[] {
  return [product.customerOrders > 0 ? "Encomenda" : null, product.notes > 0 ? "Anotado" : null].filter((tag): tag is string => tag !== null);
}

/** O lançamento por extenso, para o comprador: quem pediu, quanto e o recado. */
export function requestText(request: SuggestionRequest): string {
  const by = request.requestedBy ? `, lançada por ${request.requestedBy}` : "";
  const note = request.note ? `: "${request.note}"` : "";
  if (request.kind === "note") return `Anotação${by}${note}`;
  const customer = request.customerName ?? "cliente";
  return `Encomenda de ${decimal(request.quantity ?? 0)} un para ${customer}${by}${note}`;
}

/** A conta da linha, por extenso, conforme a base da lista. */
export function suggestionSteps(line: SuggestionLine, basis: Basis, chosen: { pack: number; packs: number; suggested: number } = line, ignoreNegative = false): { label: string; formula: string }[] {
  const ignored = ignoreNegative && line.stock < 0;
  const stock = ignored ? 0 : line.stock;
  const available = stock + line.incoming;
  const steps = [
    { label: "Estoque disponível", formula: `${decimal(stock)} em estoque${ignored ? ` (${decimal(line.stock)} conta como zero)` : ""} + ${decimal(line.incoming)} a caminho${incomingNote(line)} = ${decimal(available)}` },
  ];
  const values = `mínimo ${decimal(line.minimum)}, máximo ${decimal(line.maximum)}, faceamento ${decimal(line.facing)} e financiamento ${decimal(line.financing)}`;
  if (line.decidedBy === "stock") {
    steps.push({ label: "Estoque negativo", formula: `Faltam ${decimal(line.baseNeeded)} para o estoque voltar a zero` });
  } else if (basis === "sales") {
    // O negativo conta como zero ao repor o vendido: a dívida antiga não soma.
    const covered = Math.max(line.stock, 0) + line.incoming;
    steps.push(
      line.decidedBy === "sold"
        ? { label: "Falta para o vendido", formula: `${decimal(line.sold ?? 0)} vendidos no período − ${decimal(covered)}${line.stock < 0 ? " (estoque negativo conta como zero)" : ""} = ${decimal(line.baseNeeded)}` }
        : { label: "Vendas no período", formula: `Vendeu ${decimal(line.sold ?? 0)}: o disponível já cobre` },
    );
  } else if (line.decidedBy !== null) {
    const entry = Math.max(line.minimum, line.facing);
    const target = Math.max(line.minimum, line.maximum, line.facing, line.financing);
    steps.push(
      { label: "Vale o maior", formula: `${DECIDED_LABELS[line.decidedBy]}: ${decimal(target)} (${values})${line.locked ? "; mínimo e máximo travados à mão" : ""}` },
      {
        label: "Entra na sugestão",
        formula: basis === "maximum" ? `${decimal(available)} está abaixo de ${decimal(target)}` : `${decimal(available)} está no ${line.facing > line.minimum ? "faceamento" : "mínimo"} (${decimal(entry)}) ou abaixo dele`,
      },
      { label: "Quanto falta", formula: `${decimal(target)} − ${decimal(available)} = ${decimal(line.baseNeeded)}` },
    );
  } else {
    steps.push({ label: "Pela conta", formula: `Não compraria agora (${values})` });
  }
  if (line.requested > 0) {
    steps.push({
      label: line.customerOrders === 1 ? "Encomenda de cliente" : `${line.customerOrders} encomendas de clientes`,
      formula: `${decimal(line.baseNeeded)} + ${decimal(line.requested)} encomendado = ${decimal(line.needed)}`,
    });
  }
  if (line.needed === 0) {
    steps.push({ label: line.notes > 0 ? "Anotado pela loja" : "Quantidade", formula: "Sem quantidade sugerida: digite quanto comprar para incluir no pedido" });
    return steps;
  }
  steps.push(
    chosen.pack === 1
      ? { label: "Embalagem", formula: `Comprado por unidade: ${decimal(chosen.suggested)} un` }
      : { label: "Embalagem", formula: `${decimal(line.needed)} ÷ ${decimal(chosen.pack)} por caixa → ${decimal(chosen.packs)} cx = ${decimal(chosen.suggested)} un (arredonda para caixa fechada)` },
  );
  return steps;
}

const cell = (value: string | number | null) => {
  const text = value === null ? "" : typeof value === "number" ? String(value).replace(".", ",") : value;
  return /[";\n]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
};

/** A planilha (CSV com ponto e vírgula, para o Excel em português) do que vai ser comprado. */
export function suggestionCsv(groups: SupplierGroup[], adjustments: Adjustments): string {
  const lines = [["Fornecedor", "Filial", "Código", "Código do fornecedor", "Código de barras", "Produto", "Caixas", "Unidades por caixa", "Quantidade (un)", "Último custo (un)", "Total", "Observação"]];
  for (const group of groups) {
    for (const order of group.orders) {
      for (const line of order.lines) {
        const quantity = quantityOf(line, adjustments);
        const { pack } = packOf(line, adjustments);
        const packs = quantity / pack;
        lines.push([
          group.name, order.branchName, line.code, supplierOf(line, adjustments)?.code ?? null, line.barcode, line.name,
          pack === 1 || !Number.isInteger(packs) ? null : packs, pack, quantity, line.lastCost, lineTotal(line, quantity),
          [line.customerOrders > 0 ? "Encomenda de cliente" : null, line.notes > 0 ? "Anotado pela loja" : null].filter(Boolean).join(" e ") || null,
        ].map(cell));
      }
    }
  }
  return `\ufeff${lines.map((line) => line.join(";")).join("\r\n")}\r\n`;
}
