import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { DatabaseService } from '../database.service.js';
import { open, seal } from '../fiscal/secret-box.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { FLOW_KEY, FlowClient, FlowOutcome, Fetcher, flowUrl } from './flow-client.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

const WORKER = { worker: 'flow' };
const EVERY_MS = 30_000;
const BATCH = 20;

/** A chave de uma filial só abre com o contexto dela: copiada para outra filial no banco, não abre. */
export const keyContext = (branchId: string) => `flow:${branchId}`;

interface Claimed {
  out_id: string;
  out_branch_id: string;
  out_action: 'create' | 'cancel';
  out_key: Buffer;
  out_external_id: string | null;
  out_payload: unknown;
}

interface ClaimedNotice {
  out_id: string;
  out_branch_id: string;
  out_key: Buffer;
  out_external_id: string;
  out_status: 'accepted' | 'finished';
  out_at: Date;
}

interface ClaimedOrderNotice {
  out_id: string;
  out_branch_id: string;
  out_key: Buffer;
  out_order_id: string;
  out_kind: 'separating' | 'ready' | 'cancelled' | 'invoiced' | 'change';
  out_payload: Record<string, unknown>;
  out_at: Date;
}

/**
 * Corpo do aviso do pedido (contrato v3): o andamento vai com status e hora; a alteração, com o
 * número dela, os itens antes e depois e os totais.
 */
export function orderNoticeBody(kind: ClaimedOrderNotice['out_kind'], payload: Record<string, unknown>, at: Date): Record<string, unknown> {
  const when = new Date(at).toISOString();
  return kind === 'change' ? { ...payload, at: when } : { status: kind, ...payload, at: when };
}

/**
 * Envio das entregas do balcão ao Flow (9F-3a). A cada 30 s, reserva um lote da fila no banco,
 * chama o Flow fora de qualquer transação e grava o resultado (o banco decide nova tentativa,
 * recusa e pausa da filial). Sem FLOW_URL, fica desligada; FLOW_WORKER=off desliga só a rotina.
 */
@Injectable()
export class FlowDeliveryService implements OnApplicationBootstrap, OnModuleDestroy {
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

  get configured(): boolean {
    return this.url !== null;
  }

  onApplicationBootstrap(): void {
    if (process.env.FLOW_WORKER === 'off' || !this.url) return;
    this.timer = setInterval(() => void this.routines.track('flow_delivery', () => this.sendDue(), (n) => ({ changed: n })), EVERY_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /**
   * Confere a chave no Flow e guarda cifrada. A permissão é conferida antes: quem não pode trocar a
   * chave da filial não chega a falar com o Flow.
   */
  async setBranchKey(branchId: string, key: string): Promise<{ keyPrefix: string }> {
    if (!FLOW_KEY.test(key)) throw new AppError('FA669');
    if (!this.url) throw new AppError('FA670');
    await this.database.withContext((db) => db.query("SELECT app.require_branch_permission('flow.manage', $1)", [branchId]));
    const verdict = await new FlowClient(this.url, key, this.fetcher).verify();
    if (verdict === 'refused') throw new AppError('FA671');
    if (verdict !== 'ok') throw new AppError('FA672');
    const keyPrefix = key.slice(0, 8);
    await this.database.withContext((db) =>
      db.query('SELECT app.set_branch_flow_key($1, $2, $3)', [branchId, seal(Buffer.from(key, 'utf8'), keyContext(branchId)), keyPrefix]),
    );
    return { keyPrefix };
  }

  /**
   * Taxa de entrega para o caixa: pergunta ao Flow com a chave da filial do terminal. O caixa espera
   * até 60 s; aqui, um pouco menos, para a resposta chegar antes. Sem ligação ou sem chave, FA670;
   * Flow sem resposta, recusa ou sem a rota, FA684 (o caixa pede a taxa digitada).
   */
  async deliveryFee(input: { total: string; paymentType: string; mode: string; address: string; scheduledFor?: string }): Promise<{ fee: string }> {
    if (!this.url) throw new AppError('FA670');
    const { branchId, sealed } = await this.database.withContext(async (db) => {
      const { rows } = await db.query<{ id: string; k: Buffer | null }>(
        'SELECT branch_id AS id, encrypted_key AS k FROM app.pdv_flow_key()',
      );
      return { branchId: rows[0].id, sealed: rows[0].k };
    });
    if (!sealed) throw new AppError('FA670');
    const key = open(sealed, keyContext(branchId)).toString('utf8');
    const result = await new FlowClient(this.url, key, this.fetcher).deliveryFee(
      { total: input.total, payment_type: input.paymentType, mode: input.mode, address: input.address, scheduled_for: input.scheduledFor },
      55_000,
    );
    if (result.outcome !== 'ok' || result.feeCents === undefined) {
      this.logger.pino.info({ context: 'FlowDeliveryService', outcome: result.outcome, error: result.error }, 'Taxa de entrega sem resposta do Flow');
      throw new AppError('FA684');
    }
    return { fee: (result.feeCents / 100).toFixed(2) };
  }

  /**
   * Corrigir endereço (pedido do caixa, com a entrega parada por endereço não achado no mapa): manda
   * ao Flow e, aceito (ou já com o entregador chamado), guarda na entrega com o histórico.
   */
  async correctAddress(input: { userId: string; deliveryId: string; address: string; reference: string | null }): Promise<{ outcome: string }> {
    if (!this.url) throw new AppError('FA670');
    const target = await this.database.withContext(async (db) => (await db.query<{
      out_branch_id: string; out_flow_id: string; out_cnpj: string; out_key: Buffer | null;
    }>('SELECT * FROM app.pdv_delivery_address_target($1, $2)', [input.userId, input.deliveryId])).rows[0]);
    if (!target.out_key) throw new AppError('FA670');
    const key = open(target.out_key, keyContext(target.out_branch_id)).toString('utf8');
    const result = await new FlowClient(this.url, key, this.fetcher).correctAddress(target.out_flow_id, target.out_cnpj, input.address);
    if (result !== 'ok' && result !== 'already_assigned') {
      this.logger.pino.info({ context: 'FlowDeliveryService', delivery_id: input.deliveryId, outcome: result }, 'Flow não aceitou o endereço corrigido');
      throw new AppError(({ cancelled: 'FA013', not_found: 'FA014', invalid: 'FA012' } as Record<string, string>)[result] ?? 'FA015');
    }
    const outcome = result === 'ok' ? 'sent' : 'already_assigned';
    await this.database.withContext((db) =>
      db.query('SELECT app.pdv_delivery_address_corrected($1, $2, $3, $4, $5)', [input.userId, input.deliveryId, input.address, input.reference, outcome]),
    );
    return { outcome };
  }

  /** Uma rodada: envia o que está na fila (até acabar ou dar o lote vazio). Devolve quantas tratou. */
  async sendDue(): Promise<number> {
    if (!this.url || this.running) return 0;
    this.running = true;
    let handled = 0;
    try {
      for (;;) {
        const batch = await this.database.withContext(
          async (db) => (await db.query<Claimed>('SELECT * FROM app.flow_delivery_claim($1)', [BATCH])).rows,
          WORKER,
        );
        if (batch.length === 0) break;
        for (const item of batch) {
          await this.sendOne(item);
          handled += 1;
        }
        if (batch.length < BATCH) break;
      }
      handled += await this.notifyDue();
      handled += await this.notifyOrdersDue();
    } catch (error) {
      this.logger.pino.warn({ context: 'FlowDeliveryService', err: error }, 'Rodada de envio ao Flow falhou');
      failRoutine(error);
    } finally {
      this.running = false;
    }
    return handled;
  }

  /** Avisos ao Flow (nota autorizada, entrega baixada) que estão na vez. Devolve quantos tratou. */
  private async notifyDue(): Promise<number> {
    let handled = 0;
    for (;;) {
      const batch = await this.database.withContext(
        async (db) => (await db.query<ClaimedNotice>('SELECT * FROM app.flow_notice_claim($1)', [BATCH])).rows,
        WORKER,
      );
      for (const item of batch) {
        await this.notifyOne(item);
        handled += 1;
      }
      if (batch.length < BATCH) return handled;
    }
  }

  /** Avisos dos pedidos (separação, alteração, pronto, cancelado) na vez. Devolve quantos tratou. */
  private async notifyOrdersDue(): Promise<number> {
    let handled = 0;
    for (;;) {
      const batch = await this.database.withContext(
        async (db) => (await db.query<ClaimedOrderNotice>('SELECT * FROM app.channel_notice_claim($1)', [BATCH])).rows,
        WORKER,
      );
      for (const item of batch) {
        let result: FlowOutcome;
        try {
          const key = open(item.out_key, keyContext(item.out_branch_id)).toString('utf8');
          result = await new FlowClient(this.url as string, key, this.fetcher).orderNotice(
            item.out_order_id,
            item.out_kind,
            orderNoticeBody(item.out_kind, item.out_payload, item.out_at),
          );
        } catch (error) {
          this.logger.pino.warn({ context: 'FlowDeliveryService', err: error, notice_id: item.out_id }, 'Aviso do pedido não foi ao Flow');
          result = { outcome: 'retry', error: 'invalid_response' };
        }
        if (result.outcome !== 'ok') {
          this.logger.pino.info(
            { context: 'FlowDeliveryService', notice_id: item.out_id, kind: item.out_kind, outcome: result.outcome, error: result.error },
            'Flow não aceitou o aviso do pedido',
          );
        }
        await this.database.withContext(
          (db) => db.query('SELECT app.channel_notice_result($1, $2, $3)', [item.out_id, result.outcome, result.error ?? null]),
          WORKER,
        );
        handled += 1;
      }
      if (batch.length < BATCH) return handled;
    }
  }

  private async notifyOne(item: ClaimedNotice): Promise<void> {
    let result: FlowOutcome;
    try {
      const key = open(item.out_key, keyContext(item.out_branch_id)).toString('utf8');
      result = await new FlowClient(this.url as string, key, this.fetcher).updateStatus(item.out_external_id, {
        status: item.out_status,
        at: new Date(item.out_at).toISOString(),
      });
    } catch (error) {
      this.logger.pino.warn({ context: 'FlowDeliveryService', err: error, delivery_id: item.out_id }, 'Aviso não foi ao Flow');
      result = { outcome: 'retry', error: 'invalid_response' };
    }
    if (result.outcome !== 'ok') {
      this.logger.pino.info(
        { context: 'FlowDeliveryService', delivery_id: item.out_id, status: item.out_status, outcome: result.outcome, error: result.error },
        'Flow não aceitou o aviso da entrega',
      );
    }
    await this.database.withContext(
      (db) => db.query('SELECT app.flow_notice_result($1, $2, $3, $4)', [item.out_id, item.out_status, result.outcome, result.error ?? null]),
      WORKER,
    );
  }

  private async sendOne(item: Claimed): Promise<void> {
    let result: FlowOutcome;
    try {
      const key = open(item.out_key, keyContext(item.out_branch_id)).toString('utf8');
      const client = new FlowClient(this.url as string, key, this.fetcher);
      result =
        item.out_action === 'create'
          ? await client.createDelivery(item.out_payload)
          : await client.cancelDelivery(item.out_external_id ?? '', item.out_payload);
    } catch (error) {
      // Chave que não abre (FISCAL_ENCRYPTION_KEY trocada, por exemplo): tenta mais tarde.
      this.logger.pino.warn({ context: 'FlowDeliveryService', err: error, delivery_id: item.out_id }, 'Entrega não foi ao Flow');
      result = { outcome: 'retry', error: 'invalid_response' };
    }
    if (result.outcome !== 'ok') {
      this.logger.pino.info(
        { context: 'FlowDeliveryService', delivery_id: item.out_id, action: item.out_action, outcome: result.outcome, error: result.error },
        'Flow não aceitou a entrega',
      );
    }
    await this.database.withContext(
      (db) =>
        db.query('SELECT app.flow_delivery_result($1, $2, $3, $4, $5)', [
          item.out_id,
          item.out_action,
          result.outcome,
          result.externalId ?? null,
          result.error ?? null,
        ]),
      WORKER,
    );
  }
}
