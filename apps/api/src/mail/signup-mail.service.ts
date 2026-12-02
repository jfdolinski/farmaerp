import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import nodemailer, { Transporter } from 'nodemailer';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { mailErrorCode, openMailPassword, smtpOptions } from './mail-account.js';
import { resolvePublicMailHost } from './mail-host.js';

/** Quem se cadastrou espera o e-mail: a rotina olha a fila a cada minuto. */
const TICK_MS = 60_000;

interface Claimed {
  id: string;
  branch_id: string;
  to_address: string;
  person_name: string;
  company_name: string;
  token: string;
  from_address: string;
  smtp_host: string;
  smtp_port: number;
  encrypted_password: Buffer;
}

/**
 * Endereço público da retaguarda (WEB_URL), que vai no link do e-mail. Vem só da configuração, nunca
 * da requisição: quem se cadastra não escolhe para onde o link aponta. Fora do desenvolvimento,
 * só https. Sem valor válido, devolve null e nenhum e-mail de cadastro sai.
 */
export function signupLinkBase(env: Record<string, string | undefined> = process.env): string | null {
  const value = env.WEB_URL?.trim();
  if (!value) return null;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return null;
  }
  const secure = url.protocol === 'https:';
  const local = url.protocol === 'http:' && env.APP_ENV === 'development';
  if ((!secure && !local) || url.username || url.password) return null;
  return url.origin;
}

/** Assunto e texto do e-mail de finalizar o cadastro. Só o primeiro nome entra no texto. */
export function signupMessage(mail: Pick<Claimed, 'person_name' | 'company_name' | 'token'>, base: string) {
  const firstName = mail.person_name.split(' ')[0];
  const link = `${base}/cadastro/confirmar?t=${mail.token}`;
  return {
    subject: `Finalize o seu cadastro - ${mail.company_name}`,
    text:
      `Olá, ${firstName}.\n\n` +
      `Recebemos o seu cadastro na ${mail.company_name}. Para finalizar, abra o endereço abaixo e confirme:\n\n` +
      `${link}\n\n` +
      'O endereço vale por 48 horas. Se você não fez este cadastro, é só ignorar este e-mail.\n',
  };
}

/** Motivo curto para a tela da plataforma, sem endereços. */
function failureText(error: unknown): string {
  if (mailErrorCode(error) === 'FA627') return 'O servidor de e-mail da filial não é permitido';
  const message = error instanceof Error ? error.message : 'Falha no envio';
  return message.replace(/[^\s@<>]+@[^\s@<>]+/g, '***').slice(0, 300);
}

/**
 * E-mail de finalizar o cadastro feito na tela de entrada: pega a fila no banco (só CNPJ de filial
 * cliente com conta de e-mail), manda o link pela conta de e-mail da filial e grava o resultado.
 * O endereço de quem se cadastrou, o link e a senha da conta não vão para o log.
 */
@Injectable()
export class SignupMailService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;
  private warned = false;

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

  /** Uma rodada. Nunca lança. */
  async tick(): Promise<{ sent: number; failed: number }> {
    if (this.running) return { sent: 0, failed: 0 };
    const base = signupLinkBase();
    if (!base) {
      // Sem o endereço da retaguarda não há link para mandar: os cadastros esperam na fila.
      if (!this.warned) {
        this.warned = true;
        this.logger.pino.warn({ context: 'SignupMailService' }, 'WEB_URL não definida ou inválida: os e-mails de cadastro não saem');
      }
      return { sent: 0, failed: 0 };
    }
    this.running = true;
    let sent = 0;
    let failed = 0;
    const transports = new Map<string, Transporter>();
    // Filial com a senha recusada nesta rodada: os outros envios dela esperam (sem gastar tentativa).
    const refused = new Set<string>();
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        const claimed = await this.database.withContext(
          async (client) => (await client.query<Claimed>('SELECT * FROM app.signup_email_claim(20)')).rows,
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
            await transport.sendMail({ from: mail.from_address, to: mail.to_address, ...signupMessage(mail, base) });
            sent += 1;
          } catch (cause) {
            failed += 1;
            if (mailErrorCode(cause) === 'FA625') {
              refused.add(mail.branch_id);
              this.logger.pino.warn({ context: 'SignupMailService', signupId: mail.id, branchId: mail.branch_id, code: 'FA625' }, 'senha do e-mail da filial recusada');
              await this.authFailed(mail);
              continue;
            }
            error = failureText(cause);
            this.logger.pino.warn(
              { context: 'SignupMailService', signupId: mail.id, branchId: mail.branch_id, code: mailErrorCode(cause), errorCode: (cause as { code?: string })?.code },
              'e-mail de cadastro não enviado',
            );
          }
          await this.database.withContext(
            (client) => client.query('SELECT app.signup_email_result($1, $2, $3)', [mail.id, error === null, error]),
            { worker: 'mail' },
          );
        }
        if (claimed.length > 0) this.logger.pino.info({ context: 'SignupMailService', sent, failed }, 'e-mails de cadastro');
      });
    } catch (error) {
      this.logger.pino.error({ context: 'SignupMailService', err: error }, 'falha na rotina dos e-mails de cadastro');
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
