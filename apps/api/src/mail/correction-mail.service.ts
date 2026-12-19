import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { buildLetterPdf } from '@farmaerp/fiscal-js';
import nodemailer, { Transporter } from 'nodemailer';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { mailErrorCode, openMailPassword, smtpOptions } from './mail-account.js';
import { resolvePublicMailHost } from './mail-host.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

/** A rotina de e-mail roda a cada 5 minutos. */
const TICK_MS = 5 * 60 * 1000;

interface Claimed {
  id: string;
  branch_id: string;
  to_address: string;
  subject: string;
  body: string;
  from_address: string;
  smtp_host: string;
  smtp_port: number;
  encrypted_password: Buffer;
}

/** Motivo curto para a tela, sem endereços: senha recusada ou falha de conexão/envio. */
function failureText(error: unknown): string {
  if (mailErrorCode(error) === 'FA625') return 'O servidor de e-mail da filial recusou o usuário ou a senha';
  if (mailErrorCode(error) === 'FA627') return 'O servidor de e-mail da filial não é permitido';
  const message = error instanceof Error ? error.message : 'Falha no envio';
  return message.replace(/[^\s@<>]+@[^\s@<>]+/g, '***').slice(0, 300);
}

/**
 * Pedido de carta de correção ao fornecedor por e-mail: pega a fila no banco (só das filiais com o
 * envio ligado), manda o texto com o PDF pela conta de e-mail da filial e grava o resultado (o banco
 * marca a pendência como pedida). Endereços e senha não vão para o log.
 */
@Injectable()
export class CorrectionMailService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.MAIL_WORKER === 'off') return;
    this.timer = setInterval(() => void this.routines.track('correction_mail', () => this.tick(), (r) => ({ changed: r.sent, failed: r.failed })), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /** Uma rodada. Nunca lança. */
  async tick(): Promise<{ sent: number; failed: number }> {
    if (this.running) return { sent: 0, failed: 0 };
    this.running = true;
    let sent = 0;
    let failed = 0;
    // Uma conexão por filial na rodada.
    const transports = new Map<string, Transporter>();
    // Filial com a senha recusada nesta rodada: os outros pedidos dela esperam (sem gastar tentativa).
    const refused = new Set<string>();
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        const claimed = await this.database.withContext(
          async (client) => (await client.query<Claimed>('SELECT * FROM app.correction_email_claim(20)')).rows,
          { worker: 'mail' },
        );
        for (const mail of claimed) {
          if (refused.has(mail.branch_id)) {
            await this.authFailed(mail);
            continue;
          }
          let error: string | null = null;
          try {
            let transport = transports.get(mail.branch_id);
            if (!transport) {
              const account = { address: mail.from_address, smtp_host: mail.smtp_host, smtp_port: mail.smtp_port, imap_host: '', imap_port: 0 };
              const address = await resolvePublicMailHost(mail.smtp_host);
              transport = nodemailer.createTransport(smtpOptions(account, openMailPassword(mail.branch_id, mail.encrypted_password), address));
              transports.set(mail.branch_id, transport);
            }
            const pdf = await buildLetterPdf('Pedido de carta de correção (CC-e)', mail.body);
            await transport.sendMail({
              from: mail.from_address,
              to: mail.to_address,
              subject: mail.subject,
              text: mail.body,
              attachments: [{ filename: 'Pedido-carta-de-correcao.pdf', content: pdf, contentType: 'application/pdf' }],
            });
            sent += 1;
          } catch (cause) {
            failed += 1;
            if (mailErrorCode(cause) === 'FA625') {
              // Senha recusada: a conta para (envio e leitura) e o pedido não perde a tentativa.
              refused.add(mail.branch_id);
              this.logger.pino.warn({ context: 'CorrectionMailService', emailId: mail.id, branchId: mail.branch_id, code: 'FA625' }, 'senha do e-mail da filial recusada');
              await this.authFailed(mail);
              continue;
            }
            error = failureText(cause);
            this.logger.pino.warn(
              { context: 'CorrectionMailService', emailId: mail.id, branchId: mail.branch_id, code: mailErrorCode(cause), errorCode: (cause as { code?: string })?.code },
              'pedido de carta de correção não enviado',
            );
          }
          await this.database.withContext(
            (client) => client.query('SELECT app.correction_email_result($1, $2, $3)', [mail.id, error === null, error]),
            { worker: 'mail' },
          );
        }
        if (claimed.length > 0) this.logger.pino.info({ context: 'CorrectionMailService', sent, failed }, 'pedidos de carta de correção por e-mail');
      });
    } catch (error) {
      this.logger.pino.error({ context: 'CorrectionMailService', err: error }, 'falha na rotina de e-mail');
      failRoutine(error);
    } finally {
      for (const transport of transports.values()) transport.close();
      this.running = false;
    }
    return { sent, failed };
  }

  private authFailed(mail: Claimed) {
    return this.database.withContext((client) => client.query('SELECT app.mail_auth_failed($1, $2)', [mail.branch_id, mail.id]), { worker: 'mail' });
  }
}
