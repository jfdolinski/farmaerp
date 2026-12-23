/** Regras de apresentação da implantação de filiais. A situação de cada despesa vem pronta do banco. */

export interface OnboardingExpense {
  type_id: string;
  type_name: string;
  status: "current" | "ending" | "exempt" | "missing";
  /** Por que falta. */
  cause: "never" | "expired" | "inactive" | "future" | null;
  /** aaaa-mm */
  starts_on: string | null;
  /** aaaa-mm: último mês coberto. */
  ends_on: string | null;
  /** Filial que paga, quando é outra. */
  paid_by: string | null;
  reason: string | null;
}

export interface OnboardingBranch {
  id: string;
  name: string;
  company: string;
  created_on: string;
  expenses: OnboardingExpense[];
}

export interface Onboarding {
  /** aaaa-mm */
  month: string;
  branches: OnboardingBranch[];
}

export const STATUS_LABEL: Record<OnboardingExpense["status"], string> = {
  current: "Vigente",
  ending: "Vence em breve",
  exempt: "Não se aplica",
  missing: "Falta cadastrar",
};

const monthText = (month: string) => `${month.slice(5, 7)}/${month.slice(0, 4)}`;

/** Mês seguinte, em aaaa-mm. */
export function nextMonth(month: string): string {
  const index = Number(month.slice(0, 4)) * 12 + Number(month.slice(5, 7));
  return `${Math.floor(index / 12)}-${String((index % 12) + 1).padStart(2, "0")}`;
}

/** O que explica a situação, embaixo do nome da despesa. */
export function expenseDetail(item: OnboardingExpense): string {
  const payer = item.paid_by ? `Paga por ${item.paid_by}. ` : "";
  if (item.status === "current") return `${payer}Programação valendo neste mês.`;
  if (item.status === "ending") return `${payer}Programada só até ${monthText(item.ends_on ?? "")}.`;
  if (item.status === "exempt") return `Motivo: ${item.reason ?? ""}`;
  if (item.cause === "future" && item.starts_on) return `A programação só começa em ${monthText(item.starts_on)}.`;
  if (item.cause === "expired" && item.ends_on) return `A programação terminou em ${monthText(item.ends_on)}.`;
  if (item.cause === "inactive") return "A programação está desativada.";
  return "Nunca foi programada.";
}

/** Quantas despesas obrigatórias a filial já resolveu (vigente, vencendo ou dispensada). */
export function progress(branch: OnboardingBranch): { done: number; total: number; missing: number; ending: number } {
  const count = (status: OnboardingExpense["status"]) => branch.expenses.filter((item) => item.status === status).length;
  const missing = count("missing");
  return { done: branch.expenses.length - missing, total: branch.expenses.length, missing, ending: count("ending") };
}

export interface PendingBranch {
  id: string;
  name: string;
  missing: string[];
  ending: { name: string; until: string }[];
}

/** O que o aviso da entrada mostra: só as filiais com algo faltando ou vencendo; as que faltam primeiro. */
export function pendingBranches(data: Onboarding): PendingBranch[] {
  return data.branches
    .map((branch) => ({
      id: branch.id,
      name: branch.name,
      missing: branch.expenses.filter((item) => item.status === "missing").map((item) => item.type_name),
      ending: branch.expenses
        .filter((item) => item.status === "ending")
        .map((item) => ({ name: item.type_name, until: monthText(item.ends_on ?? "") })),
    }))
    .filter((branch) => branch.missing.length > 0 || branch.ending.length > 0)
    .sort((a, b) => Number(b.missing.length > 0) - Number(a.missing.length > 0) || a.name.localeCompare(b.name, "pt-BR"));
}
