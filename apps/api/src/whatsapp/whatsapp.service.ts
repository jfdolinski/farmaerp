import { randomInt } from 'node:crypto';
import { buildLetterPdf } from '@farmaerp/fiscal-js';
import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService, DbClient } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { countRoutine, failRoutine, RoutineLog } from '../routines/routine-log.js';
import { ConnectionState, EvolutionClient, EvolutionConfig, evolutionConfig, EvolutionUnavailable, Fetcher, INSTANCE, SendOutcome, validWebhookToken } from './evolution-client.js';

const WORKER = { worker: 'whatsapp' };
const TICK_MS = 10_000;
/** De quanto em quanto tempo a rotina confere a situação das conexões (um aviso pode ter se perdido). */
const RECONCILE_MS = 5 * 60_000;

interface Claimed {
  id: string;
  instance_name: string;
  to_phone: string;
  body: string;
  /** Tipo do anexo em PDF (pedido de compra, pedido de carta de correção), quando há. */
  attachment: string | null;
}

export interface ConnectResult {
  status: 'connected' | 'connecting';
  qrCode: string | null;
  pairingCode: string | null;
}

const record = (value: unknown): Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {};

/** Situação da mensagem que o serviço avisa, no vocabulário da fila. */
const DELIVERY: Record<string, 'delivered' | 'read' | 'error'> = { DELIVERY_ACK: 'delivered', READ: 'read', PLAYED: 'read', ERROR: 'error' };

/**
 * WhatsApp das filiais: liga o número (QR Code), envia a fila e recebe os avisos do serviço.
 * Quem decide o que sai e quando é o banco (app.whatsapp_claim: uma mensagem por número de cada
 * vez, com intervalo, limites e horário). O telefone e o texto nunca vão para o log.
 * Sem EVOLUTION_URL, EVOLUTION_API_KEY e EVOLUTION_WEBHOOK_URL, fica desligado; WHATSAPP_WORKER=off
 * desliga só a rotina.
 */
@Injectable()
export class WhatsappService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;
  private reconciledAt = 0;
  private config: EvolutionConfig | null = evolutionConfig();
  private fetcher: Fetcher = fetch;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  /** Para os testes: outra configuração (ou nenhuma) e outro cliente HTTP. */
  useEvolution(config: EvolutionConfig | null, fetcher: Fetcher = fetch): void {
    this.config = config;
    this.fetcher = fetcher;
  }

  get configured(): boolean {
    return this.config !== null;
  }

  private client(): EvolutionClient {
    if (!this.config) throw new AppError('FA364');
    return new EvolutionClient(this.config, this.fetcher);
  }

  onApplicationBootstrap(): void {
    if (process.env.WHATSAPP_WORKER === 'off' || !this.config) return;
    this.timer = setInterval(() => void this.routines.track('whatsapp', () => this.tick(), (r) => ({ read: r.sent + r.failed, changed: r.sent, failed: r.failed })), TICK_MS);
    this.timer.unref();
    this.routines.register('whatsapp_notices', () => this.creditNotices());
  }

  /** Rotina diária: põe na fila os avisos do crediário do dia (quem recebe e o texto são do banco). */
  async creditNotices(): Promise<{ read: number; changed: number }> {
    return runWithContext({ traceId: uuidv7() }, async () => {
      try {
        const result = await this.worker(async (db) => (await db.query<{ r: { read: number; changed: number } }>('SELECT app.whatsapp_credit_notices() AS r')).rows[0].r);
        if (result.changed > 0) this.logger.pino.info({ context: 'WhatsappService', ...result }, 'avisos do crediário na fila do WhatsApp');
        return result;
      } catch (error) {
        this.logger.pino.error({ context: 'WhatsappService', err: error }, 'falha nos avisos do crediário pelo WhatsApp');
        failRoutine(error);
        return { read: 0, changed: 0 };
      }
    });
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  private worker<T>(fn: (client: DbClient) => Promise<T>): Promise<T> {
    return this.database.withContext(fn, WORKER);
  }

  /** Falha do serviço vira o erro que a tela mostra; o motivo técnico fica no log. */
  private async talk<T>(fn: (client: EvolutionClient) => Promise<T>): Promise<T> {
    const client = this.client();
    try {
      return await fn(client);
    } catch (error) {
      if (!(error instanceof EvolutionUnavailable)) throw error;
      this.logger.pino.warn({ context: 'WhatsappService', reason: error.reason }, 'serviço do WhatsApp não respondeu');
      throw new AppError('FA370', { cause: error });
    }
  }

  private instanceOf(branchId: string): Promise<string> {
    return this.database.withContext(async (client) => (await client.query<{ n: string }>('SELECT app.whatsapp_prepare($1) AS n', [branchId])).rows[0].n);
  }

  private async record(instance: string, state: ConnectionState, phone: string | null = null): Promise<void> {
    await this.worker((client) => client.query('SELECT app.whatsapp_connection($1, $2, $3)', [instance, state === 'missing' ? 'close' : state, phone]));
  }

  /**
   * Liga o número da filial ou acompanha a leitura do QR Code (a tela chama de novo a cada poucos
   * segundos). Cria a conexão no serviço na primeira vez; conectada, grava o número.
   */
  async connect(branchId: string): Promise<ConnectResult> {
    const instance = await this.instanceOf(branchId);
    return this.talk(async (client) => {
      let state = await client.state(instance);
      let qr = { image: null as string | null, pairingCode: null as string | null };
      if (state === 'missing') {
        qr = await client.create(instance);
        state = 'connecting';
      } else {
        // Lendo o QR Code, a tela pergunta de novo a cada poucos segundos: os avisos já estão apontados.
        if (state !== 'connecting') await client.setWebhook(instance);
        if (state !== 'open') {
          qr = await client.connect(instance);
          state = 'connecting';
        }
      }
      await this.record(instance, state, state === 'open' ? await client.owner(instance).catch(() => null) : null);
      return { status: state === 'open' ? 'connected' : 'connecting', qrCode: qr.image, pairingCode: qr.pairingCode };
    });
  }

  /** Sai do WhatsApp neste número. As mensagens na fila esperam até ligar de novo. */
  async disconnect(branchId: string): Promise<void> {
    const instance = await this.instanceOf(branchId);
    await this.talk((client) => client.logout(instance));
    await this.record(instance, 'close');
  }

  /**
   * Aviso do serviço (sem sessão): a conexão mudou ou a mensagem foi entregue ou lida. O cabeçalho
   * prova que veio do serviço. O corpo pode trazer telefone: nada dele vai para o log.
   */
  async webhook(token: unknown, rawBody: unknown): Promise<{ status: 'ok' }> {
    const body = record(rawBody);
    const instance = body.instance;
    if (!this.config || typeof instance !== 'string' || !INSTANCE.test(instance) || !validWebhookToken(this.config.apiKey, instance, token)) {
      throw new AppError('FA002');
    }
    const event = typeof body.event === 'string' ? body.event.toLowerCase().replace(/_/g, '.') : '';
    const data = record(body.data);
    if (event === 'connection.update') {
      const state = data.state;
      if (state === 'open' || state === 'connecting' || state === 'close') {
        const wuid = typeof data.wuid === 'string' ? data.wuid : null;
        const phone = state === 'open' ? (wuid ?? (await this.client().owner(instance).catch(() => null))) : null;
        await this.record(instance, state, phone);
        this.logger.pino.info({ context: 'WhatsappService', instance, state }, 'conexão do WhatsApp mudou');
      }
    } else if (event === 'messages.update') {
      const status = typeof data.status === 'string' ? DELIVERY[data.status] : undefined;
      const keyId = typeof data.keyId === 'string' ? data.keyId : null;
      if (status && keyId && data.fromMe !== false) {
        await this.worker((client) => client.query('SELECT app.whatsapp_delivery($1, $2, $3)', [instance, keyId.slice(0, 100), status]));
      }
    }
    return { status: 'ok' };
  }

  /** Uma rodada: envia as mensagens da vez (no máximo uma por número). Nunca lança. */
  async tick(now: Date = new Date()): Promise<{ sent: number; failed: number }> {
    const round = { sent: 0, failed: 0 };
    if (this.running || !this.config) return round;
    this.running = true;
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        const client = this.client();
        if (Date.now() - this.reconciledAt >= RECONCILE_MS) {
          this.reconciledAt = Date.now();
          await this.reconcile(client);
        }
        const claimed = await this.worker(async (db) => (await db.query<Claimed>('SELECT * FROM app.whatsapp_claim($1)', [now])).rows);
        // Números diferentes saem ao mesmo tempo; cada número, uma mensagem por rodada.
        await Promise.all(claimed.map(async (message) => {
          const result = await this.deliver(client, message);
          await this.worker((db) => db.query('SELECT app.whatsapp_result($1, $2, $3, $4)', [message.id, result.outcome, result.externalId ?? null, result.error ?? null]));
          if (result.outcome === 'sent') round.sent += 1;
          else {
            round.failed += 1;
            this.logger.pino.warn({ context: 'WhatsappService', messageId: message.id, outcome: result.outcome, reason: result.error }, 'mensagem do WhatsApp não saiu');
          }
        }));
        if (round.sent > 0) this.logger.pino.info({ context: 'WhatsappService', ...round }, 'mensagens do WhatsApp enviadas');
      });
    } catch (error) {
      this.logger.pino.error({ context: 'WhatsappService', err: error }, 'falha na rotina do WhatsApp');
      failRoutine(error);
    } finally {
      this.running = false;
    }
    return round;
  }

  /** Envia uma mensagem da fila; a que tem anexo leva o PDF, montado agora a partir do texto do banco. */
  private async deliver(client: EvolutionClient, message: Claimed): Promise<SendOutcome> {
    const typingMs = 1000 + randomInt(2000);
    if (!message.attachment) return client.sendText(message.instance_name, message.to_phone, message.body, typingMs);
    let file: { name: string; pdf: Buffer };
    try {
      const source = await this.worker(async (db) =>
        (await db.query<{ title: string; file_name: string; content: string }>('SELECT * FROM app.whatsapp_attachment($1)', [message.id])).rows[0]);
      file = { name: source.file_name, pdf: await buildLetterPdf(source.title, source.content) };
    } catch (error) {
      this.logger.pino.error({ context: 'WhatsappService', messageId: message.id, err: error }, 'anexo da mensagem do WhatsApp não pôde ser montado');
      return { outcome: 'retry', error: 'O anexo não pôde ser montado' };
    }
    return client.sendDocument(message.instance_name, message.to_phone, message.body, file, typingMs);
  }

  /** Acerta a situação das conexões que o banco conhece com a do serviço. */
  private async reconcile(client: EvolutionClient): Promise<void> {
    const known = await this.worker(async (db) => (await db.query<{ instance_name: string; status: string }>('SELECT * FROM app.whatsapp_instances()')).rows);
    const NAMES: Record<string, string> = { open: 'connected', connecting: 'connecting', close: 'disconnected', missing: 'disconnected' };
    for (const row of known) {
      try {
        const state = await client.state(row.instance_name);
        if (NAMES[state] !== row.status) {
          await this.record(row.instance_name, state, state === 'open' ? await client.owner(row.instance_name).catch(() => null) : null);
          countRoutine({ changed: 1 });
        }
      } catch (error) {
        this.logger.pino.warn({ context: 'WhatsappService', instance: row.instance_name, reason: error instanceof EvolutionUnavailable ? error.reason : 'erro' }, 'situação da conexão do WhatsApp não conferida');
      }
    }
  }
}
