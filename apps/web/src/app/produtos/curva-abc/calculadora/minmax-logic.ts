// Contas da aba "Mínimo e máximo" da calculadora que a tela mostra, separadas para poderem ser testadas.
// O mínimo e o máximo vêm do banco; aqui fica só o que explica o resultado e confere o que foi digitado.

/** Número com vírgula e até `digits` casas, sem zeros sobrando (igual ao da tela da curva). */
function decimal(value: number, digits = 2): string {
  return value.toLocaleString("pt-BR", { minimumFractionDigits: 0, maximumFractionDigits: digits });
}

export const COVERAGE_FIELDS = ["aMin", "aMax", "bMin", "bMax", "cMin", "cMax", "dMin", "dMax"] as const;
export type CoverageField = (typeof COVERAGE_FIELDS)[number];
export type CoverageDays = Record<CoverageField, number>;
export type CoverageDraft = Record<CoverageField, string>;

/** O padrão sugerido: o máximo pedido para cada curva e a metade dele como mínimo. */
export const DEFAULT_COVERAGE: CoverageDays = { aMin: 5, aMax: 10, bMin: 8, bMax: 15, cMin: 10, cMax: 20, dMin: 18, dMax: 35 };

export interface CoverageRule {
  categoryId: string;
  path: string;
  group: CoverageDays | null;
  branch: CoverageDays | null;
}

export interface CoverageList {
  canManageGroup: boolean;
  canManageBranch: boolean;
  rules: CoverageRule[];
}

export type MinMaxStatus = "no_curve" | "no_days" | "below" | "within" | "above";

export interface MinMaxProduct {
  id: string;
  code: number;
  name: string;
  path: string | null;
  curve: "A" | "B" | "C" | "D" | null;
  average: number;
  daysSource: "group" | "branch" | null;
  minDays: number | null;
  maxDays: number | null;
  minimum: number | null;
  maximum: number | null;
  stock: number;
  status: MinMaxStatus;
  savedMinimum: number | null;
  savedMaximum: number | null;
  locked: boolean;
}

export interface MinMaxSimulation {
  periodDays: number;
  periodFrom: string;
  periodTo: string;
  workingDays: number;
  total: number;
  below: number;
  within: number;
  above: number;
  noCurve: number;
  noDays: number;
  listed: number;
  products: MinMaxProduct[];
}

export const STATUS_LABELS: Record<MinMaxStatus, string> = {
  below: "Abaixo do mínimo",
  within: "Dentro",
  above: "Acima do máximo",
  no_curve: "Sem curva",
  no_days: "Sem dias cadastrados",
};

/** Os dias em texto, para os campos da tela. Sem dias, campos vazios. */
export function draftOf(days: CoverageDays | null): CoverageDraft {
  const draft = {} as CoverageDraft;
  for (const field of COVERAGE_FIELDS) draft[field] = days ? String(days[field]) : "";
  return draft;
}

/** Confere os oito dias digitados; devolve os números ou o que falta arrumar, em palavras. */
export function parseCoverage(draft: CoverageDraft): { days: CoverageDays } | { problem: string } {
  const days = {} as CoverageDays;
  for (const field of COVERAGE_FIELDS) {
    const text = draft[field].trim();
    if (!/^\d{1,3}$/.test(text) || Number(text) < 1 || Number(text) > 365) {
      return { problem: `Preencha os dias de mínimo e de máximo das quatro curvas, de 1 a 365 (curva ${field[0].toUpperCase()}).` };
    }
    days[field] = Number(text);
  }
  for (const curve of ["a", "b", "c", "d"] as const) {
    if (days[`${curve}Min`] > days[`${curve}Max`]) {
      return { problem: `Na curva ${curve.toUpperCase()}, os dias de mínimo não podem passar dos dias de máximo.` };
    }
  }
  return { days };
}

/** "5 a 10 dias", ou "—" quando não há. */
export function daysText(min: number | null, max: number | null): string {
  return min === null || max === null ? "—" : `${min} a ${max} dias`;
}

/** A conta do produto, por extenso. */
export function minMaxSteps(product: MinMaxProduct): { label: string; formula: string }[] {
  if (product.status === "no_curve") {
    return [{ label: "Sem conta", formula: "O produto não tem curva gravada nesta filial: recalcule a curva ABC para ele ter mínimo e máximo." }];
  }
  if (product.status === "no_days" || product.minDays === null || product.maxDays === null) {
    return [
      {
        label: "Sem conta",
        formula: product.path
          ? `A subcategoria ${product.path} não tem dias de cobertura cadastrados.`
          : "O produto não está em uma subcategoria: sem ela não há dias de cobertura.",
      },
    ];
  }
  const daily = product.average / 30;
  const steps = [{ label: "Média limpa por dia", formula: `${decimal(product.average, 4)} ÷ 30 = ${decimal(daily, 4)}` }];
  if (product.average <= 0) {
    steps.push({ label: "Mínimo e máximo", formula: "Sem venda na média limpa: mínimo 0 e máximo 0." });
    return steps;
  }
  const rawMin = daily * product.minDays;
  const rawMax = daily * product.maxDays;
  steps.push({
    label: `Mínimo (${product.minDays} dias da curva ${product.curve})`,
    formula: `${decimal(daily, 4)} × ${product.minDays} = ${decimal(rawMin, 2)} → ${decimal(product.minimum ?? 0, 0)} (arredonda para cima; pelo menos 1)`,
  });
  steps.push({
    label: `Máximo (${product.maxDays} dias da curva ${product.curve})`,
    formula: `${decimal(daily, 4)} × ${product.maxDays} = ${decimal(rawMax, 2)} → ${decimal(product.maximum ?? 0, 0)} (arredonda para cima; nunca abaixo do mínimo)`,
  });
  return steps;
}

/** O estoque de agora comparado com o mínimo e o máximo, em palavras. */
export function stockText(product: MinMaxProduct): string {
  const stock = `Estoque de agora: ${decimal(product.stock, 3)} un.`;
  if (product.minimum === null || product.maximum === null) return stock;
  if (product.status === "below") return `${stock} Faltam ${decimal(product.minimum - product.stock, 3)} para o mínimo e ${decimal(product.maximum - product.stock, 3)} para o máximo.`;
  if (product.status === "above") return `${stock} Sobram ${decimal(product.stock - product.maximum, 3)} acima do máximo.`;
  return `${stock} Está entre o mínimo e o máximo.`;
}

/** Corte das vendas atípicas e rotina do mínimo e máximo gravados na filial. */
export interface MinMaxSettings {
  sensitivity: number;
  floor: number;
  minSales: number;
  autoEnabled: boolean;
  lastRunAt: string | null;
  canManage: boolean;
  saved: number;
  locked: number;
  gaps: MinMaxGaps;
}

/** Produtos ativos da filial pelo motivo de ficarem sem mínimo e máximo; "ready" são os que têm tudo para a conta. */
export interface MinMaxGaps {
  noCurve: number;
  noCategory: number;
  noDays: number;
  ready: number;
  /** A curva ABC da filial já foi calculada alguma vez. */
  curveRan: boolean;
}

export interface GapLine {
  id: "days" | "category" | "curve";
  /** Quantos e por quê. */
  text: string;
  /** O que fazer. */
  action: string;
}

/** Os motivos de haver produto sem mínimo e máximo, com o que fazer: primeiro os que se resolvem na tela. */
export function gapLines(gaps: MinMaxGaps): GapLine[] {
  const count = (value: number) => `${decimal(value, 0)} ${value === 1 ? "produto" : "produtos"}`;
  const lines: GapLine[] = [];
  if (gaps.noDays > 0) lines.push({ id: "days", text: `${count(gaps.noDays)} em subcategoria sem dias de cobertura`, action: "Cadastre os dias na tabela abaixo." });
  if (gaps.noCategory > 0) lines.push({ id: "category", text: `${count(gaps.noCategory)} sem subcategoria no cadastro`, action: "Escolha a subcategoria na Manutenção de produtos." });
  if (gaps.noCurve > 0) {
    lines.push(
      gaps.curveRan
        ? { id: "curve", text: `${count(gaps.noCurve)} sem curva ABC`, action: "Venderam pouco ou nada no período: ganham curva no recálculo depois de vender." }
        : { id: "curve", text: `${count(gaps.noCurve)} sem curva ABC`, action: "A curva desta filial ainda não foi calculada: use Recalcular agora na aba Curva ABC." },
    );
  }
  return lines;
}

/** O que a gravação mudaria (ou mudou). */
export interface MinMaxChange {
  periodFrom?: string;
  periodTo?: string;
  total: number;
  changed: number;
  new: number;
  removed: number;
  up: number;
  down: number;
  locked: number;
}

const plural = (count: number, one: string, many: string) => `${count} ${count === 1 ? one : many}`;

/** A prévia (ou o resultado) da gravação, em palavras. `done` troca o tempo do verbo. */
export function changeSummary(change: MinMaxChange, done: boolean): string {
  const locked = change.locked > 0 ? ` ${plural(change.locked, "produto travado fica", "produtos travados ficam")} como ${change.locked === 1 ? "está" : "estão"}.` : "";
  if (change.changed === 0) {
    return `${done ? "Nada mudou" : "Nada muda"}: o gravado já é igual à conta de agora (${plural(change.total, "produto", "produtos")} com mínimo e máximo).${locked}`;
  }
  const parts = [
    change.new > 0 ? plural(change.new, "ganha mínimo e máximo", "ganham mínimo e máximo") : "",
    change.up > 0 ? plural(change.up, "sobe", "sobem") : "",
    change.down > 0 ? plural(change.down, "desce", "descem") : "",
    change.removed > 0 ? plural(change.removed, "fica sem mínimo e máximo", "ficam sem mínimo e máximo") : "",
  ].filter(Boolean);
  const head = done ? plural(change.changed, "produto mudou", "produtos mudaram") : plural(change.changed, "produto muda", "produtos mudam");
  return `${head}: ${parts.join(", ")}.${locked}`;
}

/** O gravado do produto: "15 a 30", "40 a 80 (travado)" ou "—". */
export function savedText(minimum: number | null, maximum: number | null, locked: boolean): string {
  if (minimum === null || maximum === null) return "—";
  return `${decimal(minimum, 0)} a ${decimal(maximum, 0)}${locked ? " (travado)" : ""}`;
}

export const REASON_LABELS: Record<string, string> = { save: "gravado", routine: "rotina", lock: "travado", unlock: "destravado", shelf: "faceamento e financiamento" };

/** Faceamento e financiamento de uma filial, como estão nos campos (validade vazia: não vence). */
export interface ShelfFields {
  facing: string;
  facingUntil: string;
  financing: string;
  financingUntil: string;
}
export interface ShelfItem {
  facing: number;
  facingUntil: string | null;
  financing: number;
  financingUntil: string | null;
}

/** Confere o faceamento e o financiamento digitados (vazio vale zero). */
export function parseShelf(fields: ShelfFields): ShelfItem | { problem: string } {
  const [facing, financing] = [fields.facing, fields.financing].map((value) => value.trim() || "0");
  if ([facing, financing].some((value) => !/^\d{1,7}$/.test(value))) return { problem: "Informe o faceamento e o financiamento em números inteiros, de 0 a 9.999.999." };
  const dates = [fields.facingUntil, fields.financingUntil].filter(Boolean);
  if (dates.some((value) => !/^20\d{2}-\d{2}-\d{2}$/.test(value))) return { problem: "Informe a validade com o ano completo, como 31/12/2027." };
  return { facing: Number(facing), facingUntil: fields.facingUntil || null, financing: Number(financing), financingUntil: fields.financingUntil || null };
}

/** As filiais que mudaram, prontas para gravar, ou o que falta arrumar (com o nome da filial). */
export function shelfChanges(
  rows: ({ branch_id: string; branch_name: string } & { saved: ShelfFields })[],
  drafts: Record<string, ShelfFields>,
): { changes: { branchId: string; branchName: string; item: ShelfItem }[] } | { problem: string } {
  const changes = [];
  for (const row of rows) {
    const draft = drafts[row.branch_id];
    if (!draft) continue;
    const item = parseShelf(draft);
    if ("problem" in item) return { problem: `${row.branch_name}: ${item.problem}` };
    if (JSON.stringify(item) !== JSON.stringify(parseShelf(row.saved))) changes.push({ branchId: row.branch_id, branchName: row.branch_name, item });
  }
  return { changes };
}
