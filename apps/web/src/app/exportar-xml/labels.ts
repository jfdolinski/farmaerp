export interface ExportBranch {
  id: string;
  name: string;
  cnpj: string;
}

export interface ExportCompany {
  id: string;
  name: string;
  cnpj_root: string;
  branches: ExportBranch[];
}

export interface ExportRow {
  id: string;
  company_name: string;
  /** Quantas filiais entraram; com uma só, o nome dela vem em branch_name. */
  branches: number;
  branch_name: string | null;
  date_from: string;
  date_to: string;
  kinds: string[];
  origin: "manual" | "accountant";
  status: "queued" | "running" | "done" | "failed" | "expired";
  documents: number;
  bytes: number | string;
  parts: number;
  error_code: string | null;
  user_name: string | null;
  /** Pedida por quem está vendo a lista. */
  mine: boolean;
  created_at: string;
  finished_at: string | null;
  expires_at: string | null;
}

export interface ExportList {
  today: string;
  companies: ExportCompany[];
  exports: ExportRow[];
}

/** Tipos de documento, na ordem da tela. */
export const KINDS: { id: string; label: string; hint: string }[] = [
  { id: "nfce", label: "NFC-e emitidas", hint: "Vendas do PDV, autorizadas e canceladas." },
  { id: "nfe", label: "NF-e emitidas", hint: "Vendas com NF-e, devoluções a fornecedor e transferências." },
  { id: "events", label: "Eventos das emitidas", hint: "Cancelamentos, cartas de correção e inutilizações." },
  { id: "purchases", label: "Notas de entrada", hint: "XML das notas de compra que estão no Suri." },
  { id: "sefaz", label: "Baixados da Sefaz", hint: "Notas e eventos recebidos ainda sem lançamento, NFS-e e cartas de correção de fornecedor." },
  { id: "imported", label: "Importados", hint: "Notas trazidas do sistema anterior." },
];

export const STATUS_LABELS: Record<ExportRow["status"], string> = {
  queued: "Na fila",
  running: "Montando o arquivo",
  done: "Pronta",
  failed: "Falhou",
  expired: "Vencida",
};

/** Situações em que a tela se atualiza sozinha. */
export const RUNNING = new Set<string>(["queued", "running"]);

const iso = (date: Date) => date.toISOString().slice(0, 10);

/** Primeiro e último dia do mês de `today` (AAAA-MM-DD), deslocado em meses (-1: mês passado). */
export function monthRange(today: string, shift: number): { from: string; to: string } {
  const [year, month] = today.split("-").map(Number);
  const first = new Date(Date.UTC(year, month - 1 + shift, 1));
  const last = new Date(Date.UTC(year, month + shift, 0));
  // O mês corrente vai só até hoje: o banco recusa período que começa no futuro, e o resto não existe.
  return { from: iso(first), to: shift === 0 ? today : iso(last) };
}

export const day = (value: string) => value.split("-").reverse().join("/");

/** "01/11/2026 a 30/11/2026", ou "novembro de 2026" quando é o mês fechado. */
export function periodText(from: string, to: string): string {
  const [year, month] = from.split("-").map(Number);
  const whole = monthRange(from, 0);
  const last = new Date(Date.UTC(year, month, 0)).toISOString().slice(0, 10);
  if (from === whole.from && to === last) {
    return new Date(Date.UTC(year, month - 1, 15)).toLocaleDateString("pt-BR", { month: "long", year: "numeric", timeZone: "UTC" });
  }
  return `${day(from)} a ${day(to)}`;
}

export function kindsText(kinds: string[]): string {
  if (kinds.length === KINDS.length) return "Todos";
  return KINDS.filter((kind) => kinds.includes(kind.id)).map((kind) => kind.label).join(", ");
}
