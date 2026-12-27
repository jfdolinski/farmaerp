// Contas da Análise de preço, sem React: o nosso preço contra o resumo da concorrência.

export interface AnalysisProduct {
  id: string;
  code: number;
  name: string;
  barcode: string | null;
  stock: number;
  price: number | null;
  /** Custo e margem só para quem vê o custo no cadastro do produto. */
  cost: number | null;
  margin: number | null;
  department: string | null;
  category: string | null;
  curve: string | null;
}

export interface Analysis {
  branch_id: string;
  branches: { id: string; name: string }[];
  can_see_cost: boolean;
  rows: AnalysisProduct[];
}

export interface Summary {
  count: number;
  min: number;
  average: number;
  max: number;
  latest: string | null;
}

export interface Digest {
  product_id: string;
  all: Summary;
  city: Summary | null;
}

export type Scope = "city" | "all";
export type Situation = "above" | "below" | "lowest";

export interface AnalysisRow extends AnalysisProduct {
  market: Summary;
  difference: number | null;
  /** Diferença sobre a média da concorrência, em %. */
  percent: number | null;
}

/** O Catálogo aceita até 200 produtos por vez. */
export const BATCH = 200;

export const SITUATIONS: Record<Situation, string> = {
  above: "Acima da média",
  below: "Abaixo da média",
  lowest: "Abaixo do menor preço",
};

const cents = (value: number) => Math.round(value * 100) / 100;

/** Só os produtos com preço da concorrência na cidade escolhida (a da filial ou todas). */
export function analysisRows(products: AnalysisProduct[], found: ReadonlyMap<string, Digest>, scope: Scope): AnalysisRow[] {
  return products.flatMap((product) => {
    const market = found.get(product.id)?.[scope];
    if (!market) return [];
    const difference = product.price === null ? null : cents(product.price - market.average);
    return [{ ...product, market, difference, percent: difference === null ? null : cents((difference / market.average) * 100) }];
  });
}

export function inSituation(row: AnalysisRow, situation: Situation | ""): boolean {
  if (situation === "") return true;
  if (row.price === null || row.difference === null) return false;
  if (situation === "above") return row.difference > 0;
  if (situation === "below") return row.difference < 0;
  return row.price < row.market.min;
}

export interface Filters {
  department: string;
  category: string;
  /** A, B, C, D ou "none" (sem curva). */
  curve: string;
  situation: Situation | "";
}

export const NO_FILTERS: Filters = { department: "", category: "", curve: "", situation: "" };

export const filterRows = (rows: AnalysisRow[], filters: Filters) =>
  rows.filter(
    (row) =>
      (filters.department === "" || row.department === filters.department) &&
      (filters.category === "" || row.category === filters.category) &&
      (filters.curve === "" || (row.curve ?? "none") === filters.curve) &&
      inSituation(row, filters.situation),
  );

/** Nomes presentes nos produtos, em ordem; os das categorias, só do departamento escolhido. */
export function namesOf(products: AnalysisProduct[], field: "department" | "category", department = ""): string[] {
  const names = products
    .filter((product) => department === "" || product.department === department)
    .map((product) => product[field])
    .filter((name): name is string => name !== null);
  return [...new Set(names)].sort((x, y) => x.localeCompare(y, "pt-BR"));
}
