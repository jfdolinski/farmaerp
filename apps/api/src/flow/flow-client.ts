/**
 * Ligação com o Flow (pedidos e entregas), pelo contrato em docs/flow-api.md. O endereço vem do
 * ambiente (FLOW_URL); a chave é a de cada filial (cifrada no banco). Sem o endereço, a ligação fica
 * desligada. A chave nunca vai para o log nem para a URL, e o corpo das respostas do Flow nunca é
 * guardado (pode ter endereço e telefone): só o status HTTP e um código curto.
 */
export type Fetcher = (url: string, init: RequestInit) => Promise<Response>;

export function flowUrl(env: NodeJS.ProcessEnv = process.env): string | null {
  const url = env.FLOW_URL?.trim().replace(/\/+$/, '');
  return url && /^https?:\/\/[^\s/?#]+(\/[^\s?#]*)?$/.test(url) ? url : null;
}

/** Formato da chave da loja no Flow. */
export const FLOW_KEY = /^flw_[A-Za-z0-9_-]{16,200}$/;

/**
 * Como a chamada terminou, no vocabulário da fila (app.flow_delivery_result):
 *   ok: o Flow aceitou; retry: falha passageira; rejected: recusa definitiva;
 *   unauthorized: o Flow recusou a chave.
 */
export interface FlowOutcome {
  outcome: 'ok' | 'retry' | 'rejected' | 'unauthorized';
  /** Número da entrega no Flow (só ao criar). */
  externalId?: string;
  /** "HTTP 422 CODIGO", "timeout", "network" ou "invalid_response". */
  error?: string;
}

/** Pedidos pendentes devolvidos pelo Flow (só na busca deu ok). */
export interface FlowOrders extends FlowOutcome {
  orders?: unknown[];
}

const TIMEOUT_MS = 15_000;
/** Pedidos tratados por busca; o resto vem na próxima. */
const MAX_ORDERS = 100;
const record = (value: unknown): Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {};

/** Código curto que o Flow manda no erro, se vier no formato do contrato. */
async function errorCode(response: Response): Promise<string | null> {
  const body = record(await response.json().catch(() => null));
  return typeof body.code === 'string' && /^[A-Z0-9_]{1,40}$/.test(body.code) ? body.code : null;
}

async function classify(response: Response): Promise<FlowOutcome> {
  const code = await errorCode(response);
  const error = `HTTP ${response.status}${code ? ` ${code}` : ''}`;
  if (response.status === 401 || response.status === 403) return { outcome: 'unauthorized', error };
  if (response.status === 408 || response.status === 429 || response.status >= 500) return { outcome: 'retry', error };
  // Redirecionamento não é seguido (a chave não vai para outro endereço): conta como recusa.
  return { outcome: 'rejected', error };
}

export class FlowClient {
  constructor(
    private readonly url: string,
    private readonly key: string,
    private readonly fetcher: Fetcher = fetch,
  ) {}

  private async call(path: string, init: RequestInit, timeoutMs = TIMEOUT_MS, extraHeaders: Record<string, string> = {}): Promise<Response | FlowOutcome> {
    try {
      return await this.fetcher(`${this.url}${path}`, {
        ...init,
        redirect: 'manual',
        signal: AbortSignal.timeout(timeoutMs),
        headers: { Authorization: `Bearer ${this.key}`, Accept: 'application/json', 'Content-Type': 'application/json', ...extraHeaders },
      });
    } catch (error) {
      const name = error instanceof Error ? error.name : '';
      return { outcome: 'retry', error: name === 'TimeoutError' || name === 'AbortError' ? 'timeout' : 'network' };
    }
  }

  /** Confere a chave (GET /erp/v1/ping): 'ok', 'refused' ou 'unavailable'. */
  async verify(): Promise<'ok' | 'refused' | 'unavailable'> {
    const response = await this.call('/erp/v1/ping', { method: 'GET' });
    if (!(response instanceof Response)) return 'unavailable';
    if (response.status === 401 || response.status === 403) return 'refused';
    return response.ok ? 'ok' : 'unavailable';
  }

  /** Cria a entrega (o id do FarmaERP evita duplicar). */
  async createDelivery(payload: unknown): Promise<FlowOutcome> {
    const response = await this.call('/erp/v1/deliveries', { method: 'POST', body: JSON.stringify(payload) });
    if (!(response instanceof Response)) return response;
    if (!response.ok) return classify(response);
    const body = record(await response.json().catch(() => null));
    const id = typeof body.id === 'string' || typeof body.id === 'number' ? String(body.id) : '';
    if (id.length < 1 || id.length > 100 || /[\u0000-\u001f\u007f]/.test(id)) return { outcome: 'retry', error: 'invalid_response' };
    return { outcome: 'ok', externalId: id };
  }

  /** Cancela a entrega no Flow (a venda foi cancelada depois do envio). */
  async cancelDelivery(externalId: string, payload: unknown): Promise<FlowOutcome> {
    const response = await this.call(`/erp/v1/deliveries/${encodeURIComponent(externalId)}/cancel`, {
      method: 'POST',
      body: JSON.stringify(payload),
    });
    if (!(response instanceof Response)) return response;
    return response.ok ? { outcome: 'ok' } : classify(response);
  }

  /**
   * Avisa o Flow do andamento no FarmaERP (POST /erp/v1/deliveries/{id}/status): "accepted" quando a
   * nota da venda foi autorizada, "finished" quando o caixa baixou a entrega. 404 e 405 tentam de
   * novo: o Flow pode ainda não ter a rota (o FarmaERP é publicado antes).
   */
  async updateStatus(externalId: string, body: { status: 'accepted' | 'finished'; at: string }): Promise<FlowOutcome> {
    const response = await this.call(`/erp/v1/deliveries/${encodeURIComponent(externalId)}/status`, {
      method: 'POST',
      body: JSON.stringify(body),
    });
    if (!(response instanceof Response)) return response;
    if (response.ok) return { outcome: 'ok' };
    const result = await classify(response);
    return response.status === 404 || response.status === 405 ? { ...result, outcome: 'retry' } : result;
  }

  /**
   * Avisos do pedido (contrato v3): o andamento na loja (POST /erp/v1/orders/{id}/status, com
   * separating, ready, invoiced ou cancelled) e a alteração para o cliente aceitar (POST
   * /erp/v1/orders/{id}/changes). 404 e 405 tentam de novo: o Flow pode ainda não ter a rota.
   */
  async orderNotice(orderId: string, kind: 'separating' | 'ready' | 'cancelled' | 'invoiced' | 'change', body: unknown): Promise<FlowOutcome> {
    const path = kind === 'change' ? 'changes' : 'status';
    const response = await this.call(`/erp/v1/orders/${encodeURIComponent(orderId)}/${path}`, { method: 'POST', body: JSON.stringify(body) });
    if (!(response instanceof Response)) return response;
    if (response.ok) return { outcome: 'ok' };
    const result = await classify(response);
    return response.status === 404 || response.status === 405 ? { ...result, outcome: 'retry' } : result;
  }

  /**
   * Taxa de entrega calculada pelo Flow (POST /erp/v1/delivery-fee): o valor da venda, à vista ou a
   * prazo, a forma da entrega e o endereço. Devolve a taxa em centavos, ou o motivo de não ter.
   */
  async deliveryFee(body: unknown, timeoutMs: number): Promise<FlowOutcome & { feeCents?: number }> {
    const response = await this.call('/erp/v1/delivery-fee', { method: 'POST', body: JSON.stringify(body) }, timeoutMs);
    if (!(response instanceof Response)) return response;
    if (!response.ok) return classify(response);
    const fee = record(await response.json().catch(() => null)).fee;
    const text = typeof fee === 'number' ? fee.toFixed(2) : typeof fee === 'string' ? fee : '';
    if (!/^\d{1,6}(\.\d{1,2})?$/.test(text)) return { outcome: 'retry', error: 'invalid_response' };
    return { outcome: 'ok', feeCents: Math.round(Number(text) * 100) };
  }

  /**
   * Endereço corrigido da entrega (POST /erp/v1/deliveries/{id do Flow}/address, com o CNPJ da filial
   * em X-Store-Cnpj): o Flow procura no mapa de novo. Devolve como terminou: ok, já chamado o
   * entregador, cancelada, não achada, endereço inválido, chave recusada ou sem resposta.
   */
  async correctAddress(
    flowId: string,
    cnpj: string,
    address: string,
  ): Promise<'ok' | 'already_assigned' | 'cancelled' | 'not_found' | 'invalid' | 'unauthorized' | 'unavailable'> {
    const response = await this.call(
      `/erp/v1/deliveries/${encodeURIComponent(flowId)}/address`,
      { method: 'POST', body: JSON.stringify({ address }) },
      TIMEOUT_MS,
      { 'X-Store-Cnpj': cnpj },
    );
    if (!(response instanceof Response)) return 'unavailable';
    if (response.ok) return 'ok';
    const code = await errorCode(response);
    if (response.status === 409 && code === 'ALREADY_ASSIGNED') return 'already_assigned';
    if (response.status === 409) return 'cancelled';
    if (response.status === 404) return 'not_found';
    if (response.status === 422) return 'invalid';
    if (response.status === 401 || response.status === 403) return 'unauthorized';
    return 'unavailable';
  }

  /** Pedidos pendentes da loja (GET /erp/v1/orders?status=pending). */
  async listOrders(): Promise<FlowOrders> {
    const response = await this.call('/erp/v1/orders?status=pending', { method: 'GET' });
    if (!(response instanceof Response)) return response;
    if (!response.ok) return classify(response);
    const body = record(await response.json().catch(() => null));
    if (!Array.isArray(body.orders)) return { outcome: 'retry', error: 'invalid_response' };
    return { outcome: 'ok', orders: body.orders.slice(0, MAX_ORDERS) };
  }

  /** Confirma ao Flow o que foi feito com o pedido (o Flow tira da lista de pendentes). */
  async ackOrder(orderId: string, body: { quote_code: string | null; result: string }): Promise<FlowOutcome> {
    const response = await this.call(`/erp/v1/orders/${encodeURIComponent(orderId)}/ack`, { method: 'POST', body: JSON.stringify(body) });
    if (!(response instanceof Response)) return response;
    return response.ok ? { outcome: 'ok' } : classify(response);
  }
}
