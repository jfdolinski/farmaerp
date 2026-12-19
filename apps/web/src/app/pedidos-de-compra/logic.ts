// Contas das telas de pedido de compra, separadas para poderem ser testadas.
// O pedido, a numeração, a situação e a baixa pela nota ficam no banco.

function decimal(value: number, digits = 3): string {
  return value.toLocaleString("pt-BR", { minimumFractionDigits: 0, maximumFractionDigits: digits });
}

export const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

export type OrderStatus = "draft" | "sent" | "partial" | "received" | "closed" | "cancelled";
export type OrderAction = "send" | "reopen" | "close" | "cancel";

export const STATUS_LABEL: Record<OrderStatus, string> = {
  draft: "Rascunho",
  sent: "Enviado",
  partial: "Atendido em parte",
  received: "Atendido",
  closed: "Encerrado",
  cancelled: "Cancelado",
};

export interface OrderRow {
  id: string;
  number: number;
  status: OrderStatus;
  supplierId: string;
  supplierName: string;
  products: number;
  pending: number;
  total: number;
  createdAt: string;
  sentAt: string | null;
  finishedAt: string | null;
}

export interface OrderList {
  canManage: boolean;
  total: number;
  suppliers: { id: string; name: string }[];
  orders: OrderRow[];
}

export interface OrderItem {
  productId: string;
  code: number;
  name: string;
  barcode: string | null;
  supplierCode: string | null;
  quantity: number;
  received: number;
  pending: number;
  pack: number;
  unitCost: number | null;
  total: number | null;
  stock: number;
  /** Quantidade encomendada por clientes que este produto atende. */
  customerOrder: number;
  /** A loja anotou este produto para compra. */
  noted: boolean;
}

export interface OrderEvent {
  kind: "created" | "sent" | "reopened" | "receipt" | "receipt_reversed" | "closed" | "cancelled" | "whatsapp";
  at: string;
  userName: string | null;
  invoiceNumber: number | null;
}

export interface Order {
  id: string;
  number: number;
  status: OrderStatus;
  branchId: string;
  branchName: string;
  supplierId: string;
  supplierName: string;
  createdAt: string;
  sentAt: string | null;
  finishedAt: string | null;
  canManage: boolean;
  total: number;
  items: OrderItem[];
  invoices: { id: string; number: number; series: number; issuedAt: string; products: number; quantity: number; receivedAt: string }[];
  events: OrderEvent[];
}

/** O que dá para fazer com o pedido em cada situação. */
export function actionsFor(status: OrderStatus): OrderAction[] {
  if (status === "draft") return ["send", "cancel"];
  if (status === "sent") return ["reopen", "close", "cancel"];
  if (status === "partial") return ["close"];
  return [];
}

export const ACTION_LABEL: Record<OrderAction, string> = {
  send: "Marcar como enviado",
  reopen: "Voltar para rascunho",
  close: "Encerrar o pedido",
  cancel: "Cancelar o pedido",
};

/** O que a pessoa precisa saber antes de confirmar a ação. */
export function actionWarning(action: OrderAction, order: Pick<Order, "status" | "items">): string {
  const pending = order.items.filter((item) => item.pending > 0).length;
  if (action === "send") return "Depois de enviado, o pedido não pode mais ser alterado e passa a contar como mercadoria a caminho na sugestão de compra.";
  if (action === "reopen") return "O pedido volta para rascunho e deixa de contar como mercadoria a caminho.";
  if (action === "close")
    return `${pending === 1 ? "1 produto ainda não chegou" : `${pending} produtos ainda não chegaram`}. Encerrado, o que falta deixa de contar como mercadoria a caminho e volta para a sugestão de compra.`;
  return "O pedido cancelado não pode ser reaberto.";
}

/** A linha do histórico, por extenso. */
export function eventText(event: OrderEvent): string {
  const note = event.invoiceNumber === null ? "" : ` nº ${event.invoiceNumber}`;
  switch (event.kind) {
    case "created": return "Pedido gravado como rascunho";
    case "sent": return "Marcado como enviado";
    case "reopened": return "Voltou para rascunho";
    case "receipt": return `Baixa pela nota${note}`;
    case "receipt_reversed": return `Baixa desfeita: nota${note} estornada ou cancelada`;
    case "closed": return "Pedido encerrado com saldo em aberto";
    case "whatsapp": return "Enviado ao fornecedor pelo WhatsApp";
    default: return "Pedido cancelado";
  }
}

/** Quantidade digitada na unidade do estoque: número até 9.999.999, com até três casas. Inválida: null. */
export function parseQuantity(typed: string): number | null {
  const text = typed.trim().replace(",", ".");
  if (!/^\d{1,7}(\.\d{1,3})?$/.test(text)) return null;
  const value = Number(text);
  return value > 0 ? value : null;
}

/** Linha do rascunho na tela: a quantidade fica como texto enquanto a pessoa digita. */
export interface DraftLine {
  productId: string;
  code: number | string;
  name: string;
  quantity: string;
  pack: number | null;
  unitCost: number | null;
  /** Encomenda de cliente ou anotação da loja que o produto atende. */
  remark?: string | null;
}

/** Os itens para gravar, ou o aviso do que impede. */
export function draftItems(lines: DraftLine[]): { items: { productId: string; quantity: number }[] } | { problem: string } {
  const items = [];
  for (const line of lines) {
    const quantity = parseQuantity(line.quantity);
    if (quantity === null) return { problem: `Informe a quantidade de ${line.name} em unidades, maior que zero e com até três casas.` };
    items.push({ productId: line.productId, quantity });
  }
  return { items };
}

/** Total estimado do rascunho pelo último custo; produto sem custo não soma. */
export function draftTotal(lines: DraftLine[]): number {
  return lines.reduce((sum, line) => {
    const quantity = parseQuantity(line.quantity);
    return quantity === null || line.unitCost === null ? sum : sum + Math.round(quantity * line.unitCost * 100) / 100;
  }, 0);
}

/** "2 cx de 10 (20 un)" ou "5 un" quando a embalagem é de 1. */
export function packText(quantity: number, pack: number): string {
  if (pack === 1) return `${decimal(quantity)} un`;
  const packs = quantity / pack;
  return Number.isInteger(packs) ? `${decimal(packs)} cx de ${decimal(pack)} (${decimal(quantity)} un)` : `${decimal(quantity)} un (fora da caixa de ${decimal(pack)})`;
}

const cell = (value: string | number | null) => {
  const text = value === null ? "" : typeof value === "number" ? String(value).replace(".", ",") : value;
  return /[";\n]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
};

/** "Encomenda de cliente", "Anotado pela loja", os dois ou nada: para o comprador não cortar o item. */
export function itemRemark(item: Pick<OrderItem, "customerOrder" | "noted">): string | null {
  return [item.customerOrder > 0 ? "Encomenda de cliente" : null, item.noted ? "Anotado pela loja" : null].filter(Boolean).join(" e ") || null;
}

/** A planilha do pedido (CSV com ponto e vírgula, para o Excel em português), para mandar ao fornecedor. */
export function orderCsv(order: Pick<Order, "number" | "supplierName" | "items">): string {
  const lines = [["Pedido", "Fornecedor", "Código", "Código do fornecedor", "Código de barras", "Produto", "Caixas", "Unidades por caixa", "Quantidade (un)", "Último custo (un)", "Total", "Observação"]];
  for (const item of order.items) {
    const packs = item.quantity / item.pack;
    lines.push([
      order.number, order.supplierName, item.code, item.supplierCode, item.barcode, item.name,
      item.pack === 1 || !Number.isInteger(packs) ? null : packs, item.pack, item.quantity, item.unitCost, item.total, itemRemark(item),
    ].map(cell));
  }
  return `﻿${lines.map((line) => line.join(";")).join("\r\n")}\r\n`;
}

export const orderFileName = (order: Pick<Order, "number" | "supplierName">) =>
  `pedido-de-compra-${order.number}-${order.supplierName.normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^\w-]+/g, "-").toLowerCase()}.csv`;
