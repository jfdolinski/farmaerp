// Contas da calculadora da curva ABC que a tela mostra, separadas para poderem ser testadas.
// A classificação em si vem do banco; aqui fica só o que explica o resultado.

/** Número com vírgula e até `digits` casas, sem zeros sobrando (igual ao da tela da curva). */
function decimal(value: number, digits = 2): string {
  return value.toLocaleString("pt-BR", { minimumFractionDigits: 0, maximumFractionDigits: digits });
}

export type CurveName = "A" | "B" | "C" | "D";

export interface SimulatedProduct {
  id: string;
  code: number;
  name: string;
  category: string | null;
  quantity: number;
  average: number;
  currentCurve: CurveName | null;
  simulatedCurve: CurveName | null;
  categoryRule: boolean;
  aMin: number;
  bMin: number;
  cMin: number;
  dMin: number;
}

export type CurveCounts = Record<CurveName | "none", number>;

export interface Simulation {
  periodDays: number;
  periodFrom: string;
  periodTo: string;
  workingDays: number;
  fullDays: number;
  halfDays: number;
  closedDays: number;
  mins: { aMin: number; bMin: number; cMin: number; dMin: number };
  total: number;
  changed: number;
  listed: number;
  current: CurveCounts;
  simulated: CurveCounts;
  products: SimulatedProduct[];
}

/** O que a pessoa digitou na calculadora, como texto, até a hora de simular. */
export interface CalculatorInput {
  periodDays: string;
  endOn: string;
  aMin: string;
  bMin: string;
  cMin: string;
  dMin: string;
  calendar: Record<string, string>;
  search: string;
  onlyChanged: boolean;
}

const ORDER: (CurveName | null)[] = [null, "D", "C", "B", "A"];

/** Faixa mínima da curva para o produto (as da subcategoria, quando ele tem exceção). */
export function minOf(product: SimulatedProduct, curve: CurveName): number {
  return { A: product.aMin, B: product.bMin, C: product.cMin, D: product.dMin }[curve];
}

/** A curva logo acima da simulada; no topo, nenhuma. */
export function nextCurve(curve: CurveName | null): CurveName | null {
  const index = ORDER.indexOf(curve);
  return index === ORDER.length - 1 ? null : (ORDER[index + 1] as CurveName);
}

/** Quantas unidades a mais no período levariam o produto à curva de cima: "9 un para B", "no topo". */
export function gapText(product: SimulatedProduct, workingDays: number): string {
  const next = nextCurve(product.simulatedCurve);
  if (next === null) return "no topo";
  if (workingDays <= 0) return "—";
  const missing = Math.max(0, (minOf(product, next) * workingDays) / 30 - product.quantity);
  return `${decimal(missing, 2)} un para ${next}`;
}

/** Subiu, caiu ou ficou igual, comparando a curva gravada com a simulada. */
export function movement(product: SimulatedProduct): "up" | "down" | "same" {
  const from = ORDER.indexOf(product.currentCurve);
  const to = ORDER.indexOf(product.simulatedCurve);
  return to > from ? "up" : to < from ? "down" : "same";
}

/** A conta dos dias úteis, por extenso. */
export function workingDaysText(result: Pick<Simulation, "fullDays" | "halfDays" | "closedDays" | "workingDays">): string {
  return `${result.fullDays} dias normais × 1 + ${result.halfDays} de meio período × 0,5 + ${result.closedDays} fechados × 0 = ${decimal(result.workingDays, 1)} dias úteis`;
}

/** A conta da média do produto com os números dele: "20 ÷ 120 × 30 = 5". */
export function averageText(product: SimulatedProduct, workingDays: number): string {
  return `${decimal(product.quantity, 3)} ÷ ${decimal(workingDays, 1)} × 30 = ${decimal(product.average, 4)}`;
}

/** Por que o produto caiu na curva simulada. */
export function verdictText(product: SimulatedProduct): string {
  const average = decimal(product.average, 4);
  if (product.simulatedCurve === null) return `${average} é menor que ${decimal(product.dMin)} (faixa D): sem curva.`;
  const above = nextCurve(product.simulatedCurve);
  const upper = above ? ` e menor que ${decimal(minOf(product, above))}` : "";
  return `${average} é maior ou igual a ${decimal(minOf(product, product.simulatedCurve))}${upper}: curva ${product.simulatedCurve}.`;
}

/** Confere o que foi digitado antes de chamar a API; devolve o que falta arrumar, em palavras. */
export function inputProblem(input: CalculatorInput, yesterday: string): string | null {
  const period = Number(input.periodDays);
  if (!/^\d{1,3}$/.test(input.periodDays.trim()) || period < 7 || period > 730) return "O período vai de 7 a 730 dias.";
  if (!/^\d{4}-\d{2}-\d{2}$/.test(input.endOn) || input.endOn > yesterday) return "O período termina, no máximo, ontem.";
  const mins = [input.aMin, input.bMin, input.cMin, input.dMin].map((text) => {
    const clean = text.trim().replace(",", ".");
    return /^\d{1,6}(\.\d{1,2})?$/.test(clean) ? Number(clean) : Number.NaN;
  });
  if (mins.some((value) => Number.isNaN(value))) return "Informe as quatro faixas, com até duas casas.";
  if (!(mins[3] >= 0.01 && mins[3] < mins[2] && mins[2] < mins[1] && mins[1] < mins[0])) {
    return "As faixas precisam diminuir de A para D, e a D não pode ser menor que 0,01.";
  }
  return null;
}
