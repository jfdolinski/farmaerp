// Contas da tela de anotações de compra e encomendas, separadas para poderem ser testadas.
// A situação muda sozinha no banco quando o pedido de compra é enviado e quando a nota é lançada.

export type RequestKind = "note" | "customer_order";
export type RequestStatus = "open" | "ordered" | "arrived" | "delivered" | "dismissed";

export interface PurchaseRequest {
  id: string;
  kind: RequestKind;
  status: RequestStatus;
  productId: string;
  code: number;
  name: string;
  quantity: number | null;
  customerId: string | null;
  customerName: string | null;
  customerPhone: string | null;
  note: string | null;
  requestedBy: string | null;
  createdAt: string;
  finishedAt: string | null;
  dismissReason: string | null;
  orderId: string | null;
  orderNumber: number | null;
  stock: number;
  canDeliver: boolean;
  canDismiss: boolean;
}

export interface RequestList {
  canRequest: boolean;
  canManage: boolean;
  seesCustomers: boolean;
  waiting: number;
  ordered: number;
  toDeliver: number;
  total: number;
  requests: PurchaseRequest[];
}

export const KIND_LABEL: Record<RequestKind, string> = { note: "Anotação", customer_order: "Encomenda" };

/** A situação na língua da loja; a encomenda que chegou pede que alguém avise o cliente. */
export function statusLabel(request: Pick<PurchaseRequest, "kind" | "status">): string {
  switch (request.status) {
    case "open": return "Aguardando compra";
    case "ordered": return "Pedido feito";
    case "arrived": return request.kind === "customer_order" ? "Chegou: avisar o cliente" : "Chegou";
    case "delivered": return "Entregue ao cliente";
    default: return "Dispensada";
  }
}

/** Pede ação de alguém da loja agora: encomenda que chegou e ainda não foi entregue. */
export const needsAttention = (request: Pick<PurchaseRequest, "kind" | "status">) =>
  request.kind === "customer_order" && request.status === "arrived";

/** Para quem é a encomenda; quem não vê clientes não recebe o nome. */
export function customerText(request: Pick<PurchaseRequest, "kind" | "customerName" | "customerPhone">): string {
  if (request.kind === "note") return "—";
  if (request.customerName === null) return "Cliente (sem permissão para ver)";
  return request.customerPhone ? `${request.customerName} · ${request.customerPhone}` : request.customerName;
}

/** Quantidade da encomenda na unidade do estoque: maior que zero, até 9.999.999, com até três casas. Inválida: null. */
export function parseQuantity(typed: string): number | null {
  const text = typed.trim().replace(",", ".");
  if (!/^\d{1,7}(\.\d{1,3})?$/.test(text)) return null;
  const value = Number(text);
  return value > 0 ? value : null;
}

export interface RequestDraft {
  kind: RequestKind;
  productId: string | null;
  customerId: string | null;
  quantity: string;
  note: string;
}

/** O corpo do lançamento, ou o aviso do que falta preencher. */
export function requestBody(draft: RequestDraft): { body: { kind: RequestKind; productId: string; customerId?: string; quantity?: number; note?: string } } | { problem: string } {
  if (draft.productId === null) return { problem: "Busque e escolha o produto." };
  const note = draft.note.trim();
  if (note.length > 300) return { problem: "O recado tem até 300 caracteres." };
  if (draft.kind === "note") return { body: { kind: "note", productId: draft.productId, ...(note ? { note } : {}) } };
  if (draft.customerId === null) return { problem: "Busque e escolha o cliente da encomenda." };
  const quantity = parseQuantity(draft.quantity);
  if (quantity === null) return { problem: "Informe a quantidade encomendada em unidades, maior que zero." };
  return { body: { kind: "customer_order", productId: draft.productId, customerId: draft.customerId, quantity, ...(note ? { note } : {}) } };
}
