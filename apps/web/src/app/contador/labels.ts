export interface AccountantData {
  name: string;
  /** CNPJ do escritório ou CPF do contador, só os dígitos. */
  document: string | null;
  crc: string | null;
  phone: string | null;
  emails: string[];
  auto_send: boolean;
  send_day: number;
  kinds: string[];
  sender_branch_id: string | null;
}

/** Filial com conta de e-mail pronta para enviar. */
export interface Sender {
  id: string;
  name: string;
  address: string;
}

export interface Dispatch {
  id: string;
  /** Primeiro dia do mês enviado (AAAA-MM-DD). */
  period: string;
  trigger: "schedule" | "manual";
  status: "preparing" | "sending" | "sent" | "empty" | "failed";
  to: string[];
  documents: number;
  parts: number;
  parts_sent: number;
  bytes: number | string;
  export_status: "queued" | "running" | "done" | "failed" | "expired";
  last_error: string | null;
  attempts: number;
  user_name: string | null;
  created_at: string;
  finished_at: string | null;
}

export interface AccountantCompany {
  id: string;
  name: string;
  cnpj_root: string;
  accountant: AccountantData | null;
  senders: Sender[];
  dispatches: Dispatch[];
}

export interface AccountantList {
  today: string;
  companies: AccountantCompany[];
}

/** Situações em que a tela se atualiza sozinha. */
export const OPEN = new Set<string>(["preparing", "sending"]);

/** "novembro de 2026" a partir de "2026-11" ou "2026-11-01". */
export function monthText(month: string): string {
  const [year, number] = month.split("-").map(Number);
  return new Date(Date.UTC(year, number - 1, 15)).toLocaleDateString("pt-BR", { month: "long", year: "numeric", timeZone: "UTC" });
}

/** Os meses que dá para enviar, do mais novo para o mais antigo: o corrente e os 12 anteriores (AAAA-MM). */
export function monthOptions(today: string): string[] {
  const [year, month] = today.split("-").map(Number);
  return Array.from({ length: 13 }, (_, index) => new Date(Date.UTC(year, month - 1 - index, 1)).toISOString().slice(0, 7));
}

/** E-mails digitados (um por linha, ou separados por vírgula, ponto e vírgula ou espaço), sem repetir. */
export function parseEmails(text: string): string[] {
  return [...new Set(text.split(/[\s,;]+/).map((email) => email.trim().toLowerCase()).filter(Boolean))];
}

/** CNPJ ou CPF com a pontuação; o que não tem 11 nem 14 dígitos volta como veio. */
export function documentText(document: string | null): string {
  const digits = (document ?? "").replace(/\D/g, "");
  if (digits.length === 14) return digits.replace(/^(\d{2})(\d{3})(\d{3})(\d{4})(\d{2})$/, "$1.$2.$3/$4-$5");
  if (digits.length === 11) return digits.replace(/^(\d{3})(\d{3})(\d{3})(\d{2})$/, "$1.$2.$3-$4");
  return document ?? "";
}

export function phoneText(phone: string | null): string {
  const digits = (phone ?? "").replace(/\D/g, "");
  if (digits.length === 11) return digits.replace(/^(\d{2})(\d{5})(\d{4})$/, "($1) $2-$3");
  if (digits.length === 10) return digits.replace(/^(\d{2})(\d{4})(\d{4})$/, "($1) $2-$3");
  return phone ?? "";
}

/** Situação do envio em uma frase para a lista. */
export function dispatchStatus(row: Pick<Dispatch, "status" | "export_status" | "parts" | "parts_sent" | "last_error" | "attempts">): string {
  if (row.status === "sent") return row.parts > 1 ? `Enviado em ${row.parts} e-mails` : "Enviado";
  if (row.status === "empty") return "Nada a enviar: nenhum documento no mês";
  if (row.status === "failed") return `Falhou: ${row.last_error ?? "tente de novo"}`;
  if (row.status === "sending") return row.parts > 1 ? `Enviando (parte ${Math.min(row.parts_sent + 1, row.parts)} de ${row.parts})` : "Enviando";
  if (row.last_error) return `Nova tentativa em breve (${row.attempts} de 3): ${row.last_error}`;
  return row.export_status === "done" ? "Na fila de envio" : "Montando o arquivo";
}
