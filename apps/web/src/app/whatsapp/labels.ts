/** Tipos e textos da tela do WhatsApp (usados no servidor e no navegador). */
export interface WhatsappBranch {
  branch_id: string;
  branch_name: string;
  configured: boolean;
  uses_branch_id: string | null;
  uses_branch_name: string | null;
  status: "disconnected" | "connecting" | "connected";
  status_at: string | null;
  phone: string | null;
  paused_until: string | null;
  hourly_limit: number;
  daily_limit: number;
  interval_seconds: number;
  window_start: string;
  window_end: string;
  sent_hour: number;
  sent_today: number;
  pending: number;
}

export interface WhatsappMessage {
  id: string;
  branch_id: string;
  branch_name: string;
  sender_branch_name: string;
  kind: string;
  requested_by: string | null;
  to_phone: string;
  to_name: string | null;
  body: string;
  status: keyof typeof MESSAGE_STATUS;
  attempts: number;
  last_error: string | null;
  created_at: string;
  sent_at: string | null;
  delivered_at: string | null;
  read_at: string | null;
}

export interface BlockedNumber {
  id: string;
  phone: string;
  reason: string | null;
  created_at: string;
  author: string | null;
}

export const CONNECTION_STATUS: Record<WhatsappBranch["status"], string> = {
  connected: "Conectado",
  connecting: "Aguardando a leitura do QR Code",
  disconnected: "Desconectado",
};

export const MESSAGE_STATUS = {
  pending: "Na fila",
  sent: "Enviada",
  delivered: "Entregue",
  read: "Lida",
  failed: "Falhou",
  canceled: "Cancelada",
} as const;

export const MESSAGE_KIND: Record<string, string> = {
  test: "Teste",
  sale_invoice: "Nota da venda",
  credit_due: "Crediário a vencer",
  credit_overdue: "Crediário vencido",
  manual: "Avulsa",
  purchase_order: "Pedido de compra",
  correction_request: "Carta de correção",
};

/** O que a filial envia sozinha: um tipo de mensagem automática. */
export interface WhatsappNotice {
  kind: "sale_invoice" | "credit_due" | "credit_overdue";
  enabled: boolean;
  /** Texto da filial; sem ele, vale o padrão. */
  template: string | null;
  default_template: string;
  days: number[];
}

export const NOTICES: Record<WhatsappNotice["kind"], { title: string; about: string; fields: string; daysLabel?: string }> = {
  sale_invoice: {
    title: "Nota da venda",
    about: "Quando a nota da venda é autorizada, o cliente recebe o valor e o endereço para consultar a nota.",
    fields: "{cliente}, {filial}, {valor} e {nota}",
  },
  credit_due: {
    title: "Crediário a vencer",
    about: "Lembrete antes do vencimento. Parcelas do mesmo dia viram uma mensagem só, com a soma.",
    fields: "{cliente}, {filial}, {valor} e {vencimento}",
    daysLabel: "Dias antes do vencimento (0 avisa no dia; até 30)",
  },
  credit_overdue: {
    title: "Crediário vencido",
    about: "Aviso depois do vencimento, enquanto a parcela continua em aberto. Parcela paga não gera aviso.",
    fields: "{cliente}, {filial}, {valor} e {vencimento}",
    daysLabel: "Dias depois do vencimento (de 1 a 90)",
  },
};

/** O motivo técnico guardado na fila, em palavras. */
export function failureText(error: string | null): string {
  if (!error) return "";
  if (error === "timeout" || error === "network") return "O serviço do WhatsApp não respondeu";
  if (error === "invalid_response") return "O serviço do WhatsApp respondeu de um jeito inesperado";
  if (error === "HTTP 400") return "O número não tem WhatsApp ou a mensagem foi recusada";
  if (/^HTTP \d{3}$/.test(error)) return `O serviço do WhatsApp recusou o envio (${error.slice(5)})`;
  return error;
}

/** 554130001000 → +55 41 3000-1000 (número fora do padrão brasileiro aparece só com o +). */
export function phoneText(phone: string | null): string {
  if (!phone) return "";
  const match = /^55(\d{2})(\d{4,5})(\d{4})$/.exec(phone);
  return match ? `+55 ${match[1]} ${match[2]}-${match[3]}` : `+${phone}`;
}

/** O que a tela do cadastro recebe para oferecer a mensagem avulsa. */
export interface WhatsappRecipient {
  can_send: boolean;
  /** Telefone do cadastro, mascarado; sem telefone válido vem vazio. */
  phone?: string | null;
  /** Autorização do cliente; fornecedor não tem. */
  consent?: boolean | null;
  blocked?: boolean;
  branches?: { branch_id: string; branch_name: string; connected: boolean }[];
  recent?: {
    id: string;
    body: string;
    status: keyof typeof MESSAGE_STATUS;
    last_error: string | null;
    created_at: string;
    requested_by: string | null;
    branch_name: string;
  }[];
}
