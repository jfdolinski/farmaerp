import { Body as RequestBody, Controller, HttpCode, Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy, Post, Req, UseGuards } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { type AuthenticatedRequest, SessionGuard } from '../auth/session.guard.js';
import { asBody, requireText } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { FcmClient, PushAccessError, serviceAccountFrom, type PushKind, type PushOutcome } from './fcm.js';
import { countRoutine, failRoutine, RoutineLog } from '../routines/routine-log.js';

/**
 * Envio dos avisos ao celular. Sem a chave do Firebase (variável FCM_SERVICE_ACCOUNT) fica desligado
 * e o resto do sistema segue igual. Os testes trocam esta classe por uma simulada.
 */
@Injectable()
export class PushSender {
  private readonly client: FcmClient | null;

  constructor() {
    const account = serviceAccountFrom(process.env.FCM_SERVICE_ACCOUNT);
    this.client = account ? new FcmClient(account) : null;
  }

  get enabled(): boolean {
    return this.client !== null;
  }

  send(token: string, kind: PushKind): Promise<{ outcome: PushOutcome; status: number }> {
    if (!this.client) return Promise.resolve({ outcome: 'retry', status: 0 });
    return this.client.send(token, kind);
  }
}

/** O Suri Equipe informa (e retira, ao sair) o endereço de aviso do aparelho, preso à sessão. */
@Controller('staff-app/push-device')
@UseGuards(SessionGuard)
export class StaffPushController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post()
  @HttpCode(204)
  async register(@Req() request: AuthenticatedRequest, @RequestBody() rawBody: unknown): Promise<void> {
    const token = requireText(asBody(rawBody), 'token', 4096);
    await this.database.withContext((client) => client.query('SELECT app.register_push_device($1, $2)', [request.sessionTokenHash, token]));
  }

  @Post('remove')
  @HttpCode(204)
  async unregister(@Req() request: AuthenticatedRequest): Promise<void> {
    await this.database.withContext((client) => client.query('SELECT app.unregister_push_device($1)', [request.sessionTokenHash]));
  }
}

interface Claimed {
  id: string;
  kind: PushKind;
  devices: { id: string; token: string }[];
}

const TICK_MS = 10_000;
const BATCH = 50;

/** Rotina que tira os avisos da fila do banco e entrega ao serviço de mensagens. */
@Injectable()
export class PushService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(PushSender) private readonly sender: PushSender,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.PUSH_WORKER === 'off') return;
    if (!this.sender.enabled) {
      // Sem a variável, os avisos ficam desligados em silêncio; com ela errada, o log avisa.
      if (process.env.FCM_SERVICE_ACCOUNT?.trim()) {
        this.logger.pino.warn({ context: 'PushService' }, 'avisos ao celular desligados: FCM_SERVICE_ACCOUNT não é a chave da conta de serviço');
      }
      return;
    }
    this.timer = setInterval(() => void this.routines.track('push', () => this.tick(), (n) => ({ changed: n })), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  private query<T>(sql: string, params: unknown[] = []): Promise<T> {
    return this.database.withContext(async (client) => (await client.query<{ result: T }>(sql, params)).rows[0].result, { worker: 'push' });
  }

  /** Uma passada: quantos avisos foram entregues. Nunca lança. */
  async tick(): Promise<number> {
    if (this.running || !this.sender.enabled) return 0;
    this.running = true;
    try {
      return await runWithContext({ traceId: uuidv7() }, async () => {
        const claimed = await this.query<Claimed[]>('SELECT app.claim_push_notifications($1) AS result', [BATCH]);
        let delivered = 0;
        for (const notification of claimed) {
          if (await this.deliver(notification)) delivered += 1;
        }
        return delivered;
      });
    } catch (error) {
      this.logger.pino.error({ context: 'PushService', err: error }, 'falha na rotina dos avisos ao celular');
      failRoutine(error);
      return 0;
    } finally {
      this.running = false;
    }
  }

  /**
   * Mostra em Plataforma › Rotinas o aviso que não saiu. Aparelho que não existe mais (app
   * desinstalado) só conta como recusado; os outros casos pedem atenção.
   */
  private report(results: { outcome: PushOutcome; status: number }[]): void {
    const refused = results.filter((result) => result.outcome !== 'sent');
    if (refused.length === 0) return;
    countRoutine({ failed: refused.length });
    const problem = refused.find((result) => result.outcome !== 'invalid');
    if (!problem) return;
    const { outcome, status } = problem;
    if (status === 401 || status === 403) failRoutine(`O Google recusou a chave do Firebase (${status}). Confira FCM_SERVICE_ACCOUNT na API.`);
    else if (outcome === 'rejected') failRoutine(`O Google recusou o aviso (${status}).`);
    else failRoutine(status ? `O serviço de avisos do Google não atendeu (${status}).` : 'O serviço de avisos do Google não respondeu.');
  }

  /** Envia a cada aparelho da pessoa e registra o resultado. O log não leva endereço nem pessoa. */
  private async deliver(notification: Claimed): Promise<boolean> {
    const results = await Promise.all(notification.devices.map(async (device) => {
      try {
        return { device, ...(await this.sender.send(device.token, notification.kind)) };
      } catch (error) {
        this.logger.pino.warn({ context: 'PushService', notificationId: notification.id, err: error }, 'envio do aviso falhou; nova tentativa depois');
        // Acesso negado antes do envio: a chave não vale mais (o Google responde 400 ou 401).
        const refusedKey = error instanceof PushAccessError && error.status >= 400 && error.status < 500 && error.status !== 429;
        return { device, outcome: 'retry' as PushOutcome, status: refusedKey ? 401 : 0 };
      }
    }));
    this.report(results);
    const sent = results.some((result) => result.outcome === 'sent');
    const retry = !sent && results.some((result) => result.outcome === 'retry');
    const invalid = results.filter((result) => result.outcome === 'invalid').map((result) => result.device.id);
    for (const result of results) {
      if (result.outcome === 'rejected' || (result.outcome === 'retry' && result.status !== 0)) {
        this.logger.pino.warn(
          { context: 'PushService', notificationId: notification.id, status: result.status, outcome: result.outcome },
          'serviço de mensagens recusou o aviso',
        );
      }
    }
    await this.query('SELECT app.finish_push_notification($1, $2, $3, $4::uuid[]) AS result', [notification.id, sent, retry, invalid]);
    return sent;
  }
}
