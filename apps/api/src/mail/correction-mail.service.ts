import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { buildLetterPdf } from '@farmaerp/fiscal-js';
import nodemailer, { TransportOptions } from 'nodemailer';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';

/** A rotina de e-mail roda a cada 5 minutos. */
const TICK_MS = 5 * 60 * 1000;

interface Claimed {
  id: string;
  to_address: string;
  subject: string;
  body: string;
}

/**
 * Servidor de e-mail (SMTP) das variáveis de ambiente, definidas no EasyPanel: SMTP_HOST, SMTP_PORT,
 * SMTP_USER, SMTP_PASSWORD e SMTP_FROM. Sem SMTP_HOST ou SMTP_FROM, o envio fica desligado e os pedidos
 * esperam na fila (a tela pede o envio manual). Porta 465 usa TLS direto; as outras, STARTTLS.
 */
export function smtpSettings(env: NodeJS.ProcessEnv = process.env): (TransportOptions & { from: string }) | null {
  const host = env.SMTP_HOST?.trim();
  const from = env.SMTP_FROM?.trim();
  if (!host || !from) return null;
  const port = Number(env.SMTP_PORT ?? 587);
  return {
    host,
    port,
    secure: port === 465,
    auth: env.SMTP_USER ? { user: env.SMTP_USER, pass: env.SMTP_PASSWORD ?? '' } : undefined,
    // Só no teste, com o servidor falso local.
    ignoreTLS: env.SMTP_TEST_PLAIN === '1' && env.NODE_ENV !== 'production',
    connectionTimeout: 20_000,
    greetingTimeout: 20_000,
    socketTimeout: 30_000,
    from,
  };
}

/**
 * Pedido de carta de correção ao fornecedor por e-mail: pega a fila no banco, manda o texto com o PDF
 * e grava o resultado (o banco marca a pendência como pedida). O endereço do fornecedor não vai para
 * o log.
 */
@Injectable()
export class CorrectionMailService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.MAIL_WORKER === 'off') return;
    this.timer = setInterval(() => void this.tick(), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /** Uma rodada: sem o servidor de e-mail configurado, não faz nada. Nunca lança. */
  async tick(): Promise<{ sent: number; failed: number; configured: boolean }> {
    const settings = smtpSettings();
    if (!settings || this.running) return { sent: 0, failed: 0, configured: Boolean(settings) };
    this.running = true;
    let sent = 0;
    let failed = 0;
    const { from, ...options } = settings;
    const transport = nodemailer.createTransport(options);
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        const claimed = await this.database.withContext(
          async (client) => (await client.query<Claimed>('SELECT * FROM app.correction_email_claim(20)')).rows,
          { worker: 'mail' },
        );
        for (const mail of claimed) {
          let error: string | null = null;
          try {
            const pdf = await buildLetterPdf('Pedido de carta de correção (CC-e)', mail.body);
            await transport.sendMail({
              from,
              to: mail.to_address,
              subject: mail.subject,
              text: mail.body,
              attachments: [{ filename: 'Pedido-carta-de-correcao.pdf', content: pdf, contentType: 'application/pdf' }],
            });
            sent += 1;
          } catch (cause) {
            failed += 1;
            // Motivo curto para a tela (sem o endereço); o detalhe vai para o log.
            error = cause instanceof Error ? cause.message.replace(/[^\s@<>]+@[^\s@<>]+/g, '***').slice(0, 300) : 'Falha no envio';
            this.logger.pino.warn({ context: 'CorrectionMailService', emailId: mail.id, err: cause }, 'pedido de carta de correção não enviado');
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
    } finally {
      transport.close();
      this.running = false;
    }
    return { sent, failed, configured: true };
  }
}
