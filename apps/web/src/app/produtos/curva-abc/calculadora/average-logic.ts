// Contas da aba "Média mensal" da calculadora que a tela mostra, separadas para poderem ser testadas.
// As médias vêm do banco; aqui fica só o que explica o resultado.

/** Número com vírgula e até `digits` casas, sem zeros sobrando (igual ao da tela da curva). */
function decimal(value: number, digits = 2): string {
  return value.toLocaleString("pt-BR", { minimumFractionDigits: 0, maximumFractionDigits: digits });
}

export interface AverageProduct {
  id: string;
  code: number;
  name: string;
  quantity: number;
  salesCount: number;
  typical: number | null;
  limit: number | null;
  atypicalSales: number;
  atypicalQuantity: number;
  zeroDays: number;
  zeroCalendarDays: number;
  averageToday: number;
  averageClean: number;
  averageAvailable: number;
}

export interface AverageSimulation {
  periodDays: number;
  periodFrom: string;
  periodTo: string;
  workingDays: number;
  fullDays: number;
  halfDays: number;
  closedDays: number;
  cut: { sensitivity: number; floor: number; minSales: number };
  total: number;
  withAtypical: number;
  withZeroDays: number;
  listed: number;
  products: AverageProduct[];
}

export interface AverageDetail {
  sales: { soldAt: string; origin: "pdv" | "imported"; number: number; quantity: number; returned: number }[];
  zeroRanges: { from: string; to: string; workingDays: number }[];
}

/** O que a pessoa digitou na aba, como texto, até a hora de simular. */
export interface AverageInput {
  periodDays: string;
  endOn: string;
  calendar: Record<string, string>;
  sensitivity: string;
  floor: string;
  minSales: string;
  search: string;
  onlyAffected: boolean;
}

/** Confere o que foi digitado antes de chamar a API; devolve o que falta arrumar, em palavras. */
export function averageInputProblem(input: AverageInput, yesterday: string): string | null {
  const period = Number(input.periodDays);
  if (!/^\d{1,3}$/.test(input.periodDays.trim()) || period < 7 || period > 730) return "O período vai de 7 a 730 dias.";
  if (!/^\d{4}-\d{2}-\d{2}$/.test(input.endOn) || input.endOn > yesterday) return "O período termina, no máximo, ontem.";
  const sensitivity = Number(input.sensitivity.trim().replace(",", "."));
  if (!/^\d{1,2}([.,]\d)?$/.test(input.sensitivity.trim()) || sensitivity < 2 || sensitivity > 50) {
    return "A sensibilidade vai de 2 a 50 vezes o padrão, com até uma casa.";
  }
  if (!/^\d{1,6}$/.test(input.floor.trim()) || Number(input.floor) < 1) return "O piso é um número inteiro de unidades, a partir de 1.";
  const minSales = Number(input.minSales);
  if (!/^\d{1,3}$/.test(input.minSales.trim()) || minSales < 3 || minSales > 100) return "As vendas mínimas no período vão de 3 a 100.";
  return null;
}

/** Quanto a média muda sem as atípicas e sem os dias zerados, em relação à de hoje: "-99,7%", "+42,9%", "igual". */
export function changeText(from: number, to: number): string {
  if (from === to) return "igual";
  if (from === 0) return "—";
  const percent = ((to - from) / from) * 100;
  return `${percent > 0 ? "+" : ""}${decimal(percent, 1)}%`;
}

/** Por que o produto teve (ou não teve) corte de vendas atípicas. */
export function cutText(product: AverageProduct, minSales: number): string {
  if (product.salesCount < minSales) {
    return `Teve ${product.salesCount} ${product.salesCount === 1 ? "venda" : "vendas"} no período: com menos de ${minSales}, não há corte.`;
  }
  const pattern = `O padrão é de até ${decimal(product.typical ?? 0, 3)} un por venda; o limite ficou em ${decimal(product.limit ?? 0, 3)} un.`;
  if (product.atypicalSales === 0) return `${pattern} Nenhuma das ${product.salesCount} vendas passou do limite.`;
  return `${pattern} ${product.atypicalSales === 1 ? "1 venda passou" : `${product.atypicalSales} vendas passaram`} do limite, somando ${decimal(product.atypicalQuantity, 3)} un.`;
}

/** As três contas do produto, por extenso. */
export function averageSteps(product: AverageProduct, workingDays: number): { label: string; formula: string }[] {
  const clean = product.quantity - product.atypicalQuantity;
  const available = workingDays - product.zeroDays;
  return [
    { label: "Média de hoje", formula: `${decimal(product.quantity, 3)} ÷ ${decimal(workingDays, 1)} × 30 = ${decimal(product.averageToday, 4)}` },
    {
      label: "Sem vendas atípicas",
      formula: `(${decimal(product.quantity, 3)} − ${decimal(product.atypicalQuantity, 3)}) ÷ ${decimal(workingDays, 1)} × 30 = ${decimal(product.averageClean, 4)}`,
    },
    {
      label: "Sem atípicas e sem dias zerados",
      formula:
        available > 0
          ? `${decimal(clean, 3)} ÷ (${decimal(workingDays, 1)} − ${decimal(product.zeroDays, 1)}) × 30 = ${decimal(product.averageAvailable, 4)}`
          : "O produto ficou sem estoque em todos os dias úteis do período: média 0.",
    },
  ];
}
