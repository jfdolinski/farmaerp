import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { createHmac, timingSafeEqual } from 'node:crypto';
import { DatabaseService } from '../database.service.js';
import { open } from '../fiscal/secret-box.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { Fetcher, FlowClient, FlowOutcome, flowUrl } from './flow-client.js';
import { keyContext } from './flow-delivery.service.js';
import { countRoutine, failRoutine, RoutineLog } from '../routines/routine-log.js';

const WORKER = { worker: 'flow' };
const EVERY_MS = 30_000;
const BATCH = 20;
/** O aviso do Flow vale por 5 minutos a partir do horário assinado. */
const WEBHOOK_WINDOW_MS = 5 * 60_000;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DELIVERY_STATUS = new Set(['assigned', 'accepted', 'out_for_delivery', 'delivered', 'failed', 'cancelled']);

/**
 * Romaneio do aviso delivery.status (opcional): { code, driver }, textos curtos. Devolve o objeto
 * limpo, null sem romaneio, ou undefined fora do formato.
 */
function routeOf(value: unknown): { code: string | null; driver: string | null } | null | undefined {
  if (value === undefined || value === null) return null;
  if (typeof value !== 'object' || Array.isArray(value)) return undefined;
  const { code, driver } = value as Record<string, unknown>;
  const text = (v: unknown, max: number) =>
    v === undefined || v === null ? null : typeof v === 'string' && v.trim().length <= max && !/[\u0000-\u001f\u007f]/.test(v) ? v.trim() || null : undefined;
  const route = { code: text(code, 40), driver: text(driver, 120) };
  return route.code === undefined || route.driver === undefined ? undefined : (route as { code: string | null; driver: string | null });
}

/** O Flow pede 1000 produtos por página; é o máximo aceito. */
const PRODUCTS_LIMIT = 1000;
const OPTIONAL_PRODUCT_FIELDS = ['barcode', 'list_price', 'previous_price', 'unit', 'category', 'manufacturer', 'active_ingredient'] as const;

/** ISO 8601 com data, hora e fuso (Z ou ±hh:mm); segundos e fração opcionais. */
const ISO_DATE_TIME = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,6})?)?(?:Z|[+-](\d{2}):(\d{2}))$/;

/**
 * Hora do filtro updated_since (contrato, seção 6). Devolve o próprio texto, que o banco converte sem
 * perder os microssegundos; null sem o parâmetro; undefined fora do formato, com data que não existe
 * (31/02) ou com o parâmetro repetido.
 */
export function parseUpdatedSince(value: unknown): string | null | undefined {
  if (value === undefined) return null;
  const match = typeof value === 'string' ? ISO_DATE_TIME.exec(value) : null;
  if (!match) return undefined;
  const [year, month, day, hour, minute, second, offsetHour, offsetMinute] = match.slice(1).map((v) => (v === undefined ? 0 : Number(v)));
  const lastDay = month >= 1 && month <= 12 ? new Date(Date.UTC(year, month, 0)).getUTCDate() : 0;
  // Fusos reais vão de -12:00 a +14:00; o banco recusa a partir de 16 horas.
  if (year < 1 || day < 1 || day > lastDay || hour > 23 || minute > 59 || second > 59 || offsetMinute > 59 || offsetHour * 60 + offsetMinute > 14 * 60) {
    return undefined;
  }
  return match[0];
}

interface FlowProductRow {
  code: string;
  barcode: string | null;
  name: string;
  price: string;
  list_price: string | null;
  unit: string | null;
  category: string | null;
  stock: string;
  manufacturer: string | null;
  active_ingredient: string | null;
  updated_at: Date;
  previous_price: string | null;
}

export interface FlowProductsPage {
  products: Record<string, string>[];
  next_cursor: string | null;
}

interface ClaimedBranch {
  out_branch_id: string;
  out_key: Buffer;
}

interface Applied {
  result: 'created' | 'cancelled' | 'already_sold' | 'rejected';
  quote_code: string | null;
}

const record = (value: unknown): Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {};

/**
 * Pedidos do Flow (9F-3b). A cada 30 s, reserva as filiais cuja vez chegou (a cada 2 minutos, ou na
 * hora com o aviso order.created), busca os pedidos pendentes, aplica cada um no banco (orçamento
 * criado, cancelado ou recusado) e confirma ao Flow. Confirmação perdida não duplica: o pedido volta
 * na busca seguinte e o banco acha o orçamento pelo número do pedido.
 *
 * Também recebe os avisos do Flow (webhook), assinados com a chave da filial.
 */
@Injectable()
export class FlowOrderService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | null = null;
  private url: string | null = flowUrl();
  private fetcher: Fetcher = fetch;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  /** Para os testes: outro endereço (ou nenhum) e outro cliente HTTP. */
  useFlow(url: string | null, fetcher: Fetcher = fetch): void {
    this.url = url;
    this.fetcher = fetcher;
  }

  onApplicationBootstrap(): void {
    if (process.env.FLOW_WORKER === 'off' || !this.url) return;
    this.timer = setInterval(() => void this.routines.track('flow_orders', () => this.pollDue()), EVERY_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /** Uma rodada: busca os pedidos das filiais cuja vez chegou. Devolve quantas filiais tratou. */
  async pollDue(): Promise<number> {
    if (!this.url || this.running) return 0;
    this.running = true;
    let handled = 0;
    try {
      for (;;) {
        const batch = await this.database.withContext(
          async (db) => (await db.query<ClaimedBranch>('SELECT * FROM app.flow_order_claim($1)', [BATCH])).rows,
          WORKER,
        );
        for (const branch of batch) {
          await this.pollBranch(branch);
          handled += 1;
        }
        if (batch.length < BATCH) break;
      }
    } catch (error) {
      this.logger.pino.warn({ context: 'FlowOrderService', err: error }, 'Rodada de busca de pedidos do Flow falhou');
      failRoutine(error);
    } finally {
      this.running = false;
    }
    return handled;
  }

  private async pollBranch(branch: ClaimedBranch): Promise<void> {
    const branchId = branch.out_branch_id;
    let outcome: FlowOutcome = { outcome: 'ok' };
    try {
      const key = open(branch.out_key, keyContext(branchId)).toString('utf8');
      const client = new FlowClient(this.url as string, key, this.fetcher);
      const list = await client.listOrders();
      if (list.outcome !== 'ok') {
        outcome = list;
      } else {
        for (const raw of list.orders ?? []) {
          const order = record(raw);
          // O contrato manda o número como texto; número puro também serve.
          if (typeof order.id === 'number' && Number.isSafeInteger(order.id)) order.id = String(order.id);
          let applied: Applied;
          try {
            applied = await this.database.withContext(
              async (db) =>
                (await db.query<{ r: Applied }>('SELECT app.flow_order_apply($1, $2::jsonb) AS r', [branchId, JSON.stringify(order)])).rows[0].r,
              WORKER,
            );
          } catch (error) {
            // Pedido sem número ou situação: não tem como confirmar. O corpo do pedido nunca vai para o log.
            this.logger.pino.warn({ context: 'FlowOrderService', branch_id: branchId, code: (error as { code?: string }).code }, 'Pedido do Flow não aplicado');
            countRoutine({ read: 1, failed: 1 });
            if (outcome.outcome === 'ok') outcome = { outcome: 'retry', error: 'invalid_response' };
            continue;
          }
          countRoutine({ read: 1, changed: 1 });
          const ack = await client.ackOrder(order.id as string, { quote_code: applied.quote_code, result: applied.result });
          if (ack.outcome === 'unauthorized') {
            outcome = ack;
            break;
          }
          if (ack.outcome !== 'ok' && outcome.outcome === 'ok') outcome = ack;
        }
      }
    } catch (error) {
      // Chave que não abre (FISCAL_ENCRYPTION_KEY trocada, por exemplo): tenta na próxima vez.
      this.logger.pino.warn({ context: 'FlowOrderService', err: error, branch_id: branchId }, 'Busca de pedidos do Flow falhou');
      outcome = { outcome: 'retry', error: 'invalid_response' };
    }
    if (outcome.outcome !== 'ok') {
      this.logger.pino.info({ context: 'FlowOrderService', branch_id: branchId, outcome: outcome.outcome, error: outcome.error }, 'Busca de pedidos do Flow não terminou');
    }
    await this.database.withContext(
      (db) =>
        db.query('SELECT app.flow_poll_result($1, $2, $3)', [
          branchId,
          outcome.outcome,
          outcome.outcome === 'ok' ? null : (outcome.error ?? 'invalid_response'),
        ]),
      WORKER,
    );
  }

  /**
   * Confere a assinatura do Flow: HMAC-SHA256 de "{timestamp}.{corpo}" com a chave da filial,
   * comparado em tempo constante, e o horário dentro de 5 minutos. Horário fora, assinatura errada
   * ou filial sem chave têm a mesma resposta (FA674), sem dizer qual foi o caso. Filial inexistente
   * também é FA674, ou FA006 com notFound (lista de produtos, contrato seção 6).
   */
  private async verifySignature(
    branchId: string,
    body: Buffer | undefined,
    timestamp: unknown,
    signature: unknown,
    notFound = false,
  ): Promise<Buffer> {
    const refused = () => new AppError('FA674');
    const missing = () => (notFound ? new AppError('FA006') : refused());
    if (!UUID.test(branchId)) throw missing();
    const branch = await this.database.withContext(
      async (db) => (await db.query<{ known: boolean; sealed: Buffer | null }>('SELECT * FROM app.flow_branch_key($1)', [branchId])).rows[0],
      WORKER,
    );
    if (!branch.known) throw missing();
    if (typeof timestamp !== 'string' || !/^\d{1,12}$/.test(timestamp)) throw refused();
    if (Math.abs(Date.now() - Number(timestamp) * 1000) > WEBHOOK_WINDOW_MS) throw refused();
    const match = typeof signature === 'string' ? /^sha256=([0-9a-f]{64})$/.exec(signature) : null;
    if (!match || !Buffer.isBuffer(body) || !branch.sealed) throw refused();
    let key: string;
    try {
      key = open(branch.sealed, keyContext(branchId)).toString('utf8');
    } catch {
      throw refused();
    }
    const expected = createHmac('sha256', key).update(`${timestamp}.`).update(body).digest();
    if (!timingSafeEqual(expected, Buffer.from(match[1], 'hex'))) throw refused();
    return body;
  }

  /**
   * Lista de produtos da filial para o Flow (contrato, seção 6), em páginas pela ordem do código.
   * Assinada como o webhook, com corpo vazio. O cursor é o último código da página, em base64url.
   * Campo opcional vazio não vai. Com updated_since, só os produtos alterados a partir da hora.
   */
  async products(
    branchId: string,
    limit: unknown,
    cursor: unknown,
    timestamp: unknown,
    signature: unknown,
    updatedSince?: unknown,
  ): Promise<FlowProductsPage> {
    await this.verifySignature(branchId, Buffer.alloc(0), timestamp, signature, true);
    const size = limit === undefined ? PRODUCTS_LIMIT : typeof limit === 'string' && /^[1-9]\d{0,3}$/.test(limit) ? Number(limit) : 0;
    if (size < 1 || size > PRODUCTS_LIMIT) throw new AppError('FA005');
    let after: string | null = null;
    if (cursor !== undefined) {
      after = typeof cursor === 'string' && /^[A-Za-z0-9_-]{1,40}$/.test(cursor) ? Buffer.from(cursor, 'base64url').toString('utf8') : '';
      if (!/^[1-9]\d{0,17}$/.test(after)) throw new AppError('FA005');
    }
    const since = parseUpdatedSince(updatedSince);
    if (since === undefined) throw new AppError('FA005');
    const rows = await this.database.withContext(
      async (db) =>
        (await db.query<FlowProductRow>('SELECT * FROM app.flow_products($1, $2, $3, $4::timestamptz)', [branchId, after, size + 1, since])).rows,
      WORKER,
    );
    const page = rows.slice(0, size);
    return {
      products: page.map((row) => {
        const product: Record<string, string> = {
          code: String(row.code),
          name: row.name,
          price: row.price,
          stock: row.stock,
          updated_at: row.updated_at.toISOString(),
        };
        for (const field of OPTIONAL_PRODUCT_FIELDS) {
          const value = row[field];
          if (value !== null) product[field] = value;
        }
        return product;
      }),
      next_cursor: rows.length > size ? Buffer.from(String(page[page.length - 1].code)).toString('base64url') : null,
    };
  }

  /**
   * Cliente da loja pelo CPF (contrato, seção 4b), assinada como o webhook. Achou: código, nome,
   * e-mail, telefones e endereços; não achou: null. O CPF não vai para o log.
   */
  async customerLookup(branchId: string, rawBody: Buffer | undefined, timestamp: unknown, signature: unknown): Promise<{ customer: unknown }> {
    const signed = await this.verifySignature(branchId, rawBody, timestamp, signature);
    let body: Record<string, unknown>;
    try {
      body = record(JSON.parse(signed.toString('utf8')));
    } catch {
      throw new AppError('FA005');
    }
    if (typeof body.document !== 'string' || !/^\d{11}$/.test(body.document)) throw new AppError('FA005');
    const customer = await this.database.withContext(
      async (db) => (await db.query<{ r: unknown }>('SELECT app.flow_customer_lookup($1, $2) AS r', [branchId, body.document])).rows[0].r,
      WORKER,
    );
    return { customer };
  }

  /** Aviso do Flow para a filial (contrato, seção 5). */
  async webhook(branchId: string, rawBody: Buffer | undefined, timestamp: unknown, signature: unknown): Promise<{ status: string }> {
    const signed = await this.verifySignature(branchId, rawBody, timestamp, signature);

    let body: Record<string, unknown>;
    try {
      body = record(JSON.parse(signed.toString('utf8')));
    } catch {
      throw new AppError('FA675');
    }
    if (body.event === 'delivery.status') {
      const at = typeof body.at === 'string' ? new Date(body.at) : null;
      const route = routeOf(body.route);
      if (route === undefined || typeof body.delivery_id !== 'string' || !UUID.test(body.delivery_id) || typeof body.status !== 'string'
        || !DELIVERY_STATUS.has(body.status) || !at || Number.isNaN(at.getTime()) || at.getTime() > Date.now() + 86_400_000) {
        throw new AppError('FA675');
      }
      const found = await this.database.withContext(
        async (db) =>
          (
            await db.query<{ r: boolean }>('SELECT app.flow_delivery_status($1, $2, $3, $4, $5::jsonb) AS r', [
              branchId,
              body.delivery_id,
              body.status,
              at,
              route === null ? null : JSON.stringify(route),
            ])
          ).rows[0].r,
        WORKER,
      );
      return { status: found ? 'ok' : 'ignored' };
    }
    if (body.event === 'order.created') {
      await this.database.withContext((db) => db.query('SELECT app.flow_order_request($1)', [branchId]), WORKER);
      // Com a rotina ligada, busca já (sem esperar a rodada).
      if (this.timer) setTimeout(() => void this.pollDue(), 0).unref();
      return { status: 'ok' };
    }
    // Entrega parada antes de virar chamada (endereço não achado, origem da loja, chamada que falhou);
    // "problem": null apaga.
    if (body.event === 'delivery.problem') {
      const at = typeof body.at === 'string' ? new Date(body.at) : null;
      const problem = body.problem;
      if (typeof body.delivery_id !== 'string' || !UUID.test(body.delivery_id) || typeof body.flow_id !== 'string' || body.flow_id.length < 1
        || body.flow_id.length > 100 || !at || Number.isNaN(at.getTime())
        || (problem !== null && (typeof problem !== 'object' || Array.isArray(problem)))) {
        throw new AppError('FA675');
      }
      const found = await this.database.withContext(
        async (db) =>
          (await db.query<{ r: boolean }>('SELECT app.flow_delivery_problem($1, $2, $3, $4, $5::jsonb) AS r', [
            branchId, body.delivery_id, body.flow_id, at, problem === null ? null : JSON.stringify(problem),
          ])).rows[0].r,
        WORKER,
      );
      return { status: found ? 'ok' : 'ignored' };
    }
    // Resposta do cliente à alteração da separação (contrato v3).
    if (body.event === 'order.change_answered') {
      if (typeof body.order_id !== 'string' || body.order_id.length < 1 || body.order_id.length > 100 || typeof body.change_id !== 'string'
        || !UUID.test(body.change_id) || typeof body.accepted !== 'boolean') {
        throw new AppError('FA675');
      }
      const outcome = await this.database.withContext(
        async (db) =>
          (await db.query<{ r: string }>('SELECT app.channel_answer_change($1, $2, $3, $4) AS r', [branchId, body.order_id, body.change_id, body.accepted]))
            .rows[0].r,
        WORKER,
      );
      return { status: outcome === 'ignored' ? 'ignored' : 'ok' };
    }
    // Evento que esta versão não conhece: aceito e ignorado.
    return { status: 'ignored' };
  }
}
