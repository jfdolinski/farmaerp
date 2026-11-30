import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { createHmac, timingSafeEqual } from 'node:crypto';
import { DatabaseService } from '../database.service.js';
import { open } from '../fiscal/secret-box.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { Fetcher, FlowClient, FlowOutcome, flowUrl } from './flow-client.js';
import { keyContext } from './flow-delivery.service.js';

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
  ) {}

  /** Para os testes: outro endereço (ou nenhum) e outro cliente HTTP. */
  useFlow(url: string | null, fetcher: Fetcher = fetch): void {
    this.url = url;
    this.fetcher = fetcher;
  }

  onApplicationBootstrap(): void {
    if (process.env.FLOW_WORKER === 'off' || !this.url) return;
    this.timer = setInterval(() => void this.pollDue(), EVERY_MS);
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
            if (outcome.outcome === 'ok') outcome = { outcome: 'retry', error: 'invalid_response' };
            continue;
          }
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
   * Aviso do Flow para a filial. A assinatura é o HMAC-SHA256 de "{timestamp}.{corpo cru}" com a
   * chave da filial; horário fora de 5 minutos, assinatura errada, filial sem chave ou inexistente
   * têm a mesma resposta (FA674), sem dizer qual foi o caso.
   */
  async webhook(branchId: string, rawBody: Buffer | undefined, timestamp: unknown, signature: unknown): Promise<{ status: string }> {
    const refused = () => new AppError('FA674');
    if (!UUID.test(branchId) || typeof timestamp !== 'string' || !/^\d{1,12}$/.test(timestamp)) throw refused();
    if (Math.abs(Date.now() - Number(timestamp) * 1000) > WEBHOOK_WINDOW_MS) throw refused();
    const match = typeof signature === 'string' ? /^sha256=([0-9a-f]{64})$/.exec(signature) : null;
    if (!match || !Buffer.isBuffer(rawBody)) throw refused();
    const sealed = await this.database.withContext(
      async (db) => (await db.query<{ k: Buffer | null }>('SELECT app.flow_webhook_key($1) AS k', [branchId])).rows[0].k,
      WORKER,
    );
    if (!sealed) throw refused();
    let key: string;
    try {
      key = open(sealed, keyContext(branchId)).toString('utf8');
    } catch {
      throw refused();
    }
    const expected = createHmac('sha256', key).update(`${timestamp}.`).update(rawBody).digest();
    if (!timingSafeEqual(expected, Buffer.from(match[1], 'hex'))) throw refused();

    let body: Record<string, unknown>;
    try {
      body = record(JSON.parse(rawBody.toString('utf8')));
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
    // Evento que esta versão não conhece: aceito e ignorado.
    return { status: 'ignored' };
  }
}
