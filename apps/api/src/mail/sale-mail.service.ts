import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { buildDanfe, buildDanfeNfce } from '@farmaerp/fiscal-js';
import nodemailer, { Transporter } from 'nodemailer';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { mailErrorCode, openMailPassword, smtpOptions } from './mail-account.js';
import { resolvePublicMailHost } from './mail-host.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

/** A compra do cliente sai logo: a rotina olha a fila a cada minuto. */
const TICK_MS = 60_000;

interface Claimed {
  id: string;
  branch_id: string;
  to_address: string;
  subject: string;
  body: string;
  model: '55' | '65';
  access_key: string;
  xml: string;
  from_address: string;
  smtp_host: string;
  smtp_port: number;
  encrypted_password: Buffer;
}

/** Motivo curto para a tela, sem endereços. */
function failureText(error: unknown): string {
  if (mailErrorCode(error) === 'FA627') return 'O servidor de e-mail da filial não é permitido';
  const message = error instanceof Error ? error.message : 'Falha no envio';
  return message.replace(/[^\s@<>]+@[^\s@<>]+/g, '***').slice(0, 300);
}

/**
 * Compra do cliente por e-mail: pega a fila no banco (só clientes com o consentimento, filiais com o
 * envio ligado), manda o DANFE em PDF e o XML da nota pela conta de e-mail da filial e grava o
 * resultado. O endereço do cliente e a senha não vão para o log.
 */
@Injectable()
export class SaleMailService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.MAIL_WORKER === 'off') return;
    this.timer = setInterval(() => void this.routines.track('sale_mail', () => this.tick(), (r) => ({ changed: r.sent, failed: r.failed })), TICK_MS);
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
    const transports = new Map<string, Transporter>();
    // Filial com a senha recusada nesta rodada: os outros envios dela esperam (sem gastar tentativa).
    const refused = new Set<string>();
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        const claimed = await this.database.withContext(
          async (client) => (await client.query<Claimed>('SELECT * FROM app.sale_email_claim(20)')).rows,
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
            const nfe = mail.model === '55';
            const label = nfe ? 'NFe' : 'NFCe';
            const pdf = nfe ? await buildDanfe(mail.xml) : await buildDanfeNfce(mail.xml);
            await transport.sendMail({
              from: mail.from_address,
              to: mail.to_address,
              subject: mail.subject,
              text: mail.body,
              attachments: [
                { filename: `DANFE-${label}-${mail.access_key}.pdf`, content: pdf, contentType: 'application/pdf' },
                { filename: `${label}-${mail.access_key}.xml`, content: Buffer.from(mail.xml, 'utf8'), contentType: 'application/xml' },
              ],
            });
            sent += 1;
          } catch (cause) {
            failed += 1;
            if (mailErrorCode(cause) === 'FA625') {
              refused.add(mail.branch_id);
              this.logger.pino.warn({ context: 'SaleMailService', emailId: mail.id, branchId: mail.branch_id, code: 'FA625' }, 'senha do e-mail da filial recusada');
              await this.authFailed(mail);
              continue;
            }
            error = failureText(cause);
            this.logger.pino.warn(
              { context: 'SaleMailService', emailId: mail.id, branchId: mail.branch_id, code: mailErrorCode(cause), errorCode: (cause as { code?: string })?.code },
              'compra do cliente não enviada por e-mail',
            );
          }
          await this.database.withContext(
            (client) => client.query('SELECT app.sale_email_result($1, $2, $3)', [mail.id, error === null, error]),
            { worker: 'mail' },
          );
        }
        if (claimed.length > 0) this.logger.pino.info({ context: 'SaleMailService', sent, failed }, 'compras dos clientes por e-mail');
      });
    } catch (error) {
      this.logger.pino.error({ context: 'SaleMailService', err: error }, 'falha na rotina de envio das compras');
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
