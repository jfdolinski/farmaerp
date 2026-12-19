import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import nodemailer, { Transporter } from 'nodemailer';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { mailErrorCode, openMailPassword, smtpOptions } from './mail-account.js';
import { resolvePublicMailHost } from './mail-host.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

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

interface ClaimedNotice {
  ids: string[];
  branch_id: string;
  total: number;
  company_name: string;
  branch_name: string;
  cnpj: string;
  recipients: string[];
  from_address: string;
  smtp_host: string;
  smtp_port: number;
  encrypted_password: Buffer;
}

const formatCnpj = (value: string) => value.replace(/^([0-9A-Z]{2})([0-9A-Z]{3})([0-9A-Z]{3})([0-9A-Z]{4})(\d{2})$/, '$1.$2.$3/$4-$5');

/**
 * Aviso de cadastro novo para o administrador da plataforma. Sai pela conta da loja, e a cópia fica
 * na caixa de saída dela: por isso não leva nome, e-mail nem WhatsApp de quem se cadastrou.
 */
export function signupNoticeMessage(notice: Pick<ClaimedNotice, 'total' | 'company_name' | 'branch_name' | 'cnpj'>, base: string | null) {
  const many = notice.total > 1;
  const where = base ? `Plataforma > Cadastros: ${base}/plataforma?aba=cadastros` : 'Plataforma > Cadastros, na retaguarda';
  return {
    subject: `${many ? `${notice.total} cadastros novos` : 'Cadastro novo'} na tela de entrada - ${notice.company_name}`,
    text:
      `${many ? `Chegaram ${notice.total} cadastros novos` : 'Chegou um cadastro novo'} pela tela de entrada do Suri, ` +
      `com o CNPJ ${formatCnpj(notice.cnpj)} (${notice.company_name}, ${notice.branch_name}).\n\n` +
      `Veja em ${where}\n\n` +
      'Este aviso não leva os dados de quem se cadastrou.\n',
  };
}


/** Motivo curto para a tela da plataforma, sem endereços. */
function failureText(error: unknown): string {
  if (mailErrorCode(error) === 'FA627') return 'O servidor de e-mail da filial não é permitido';
  const message = error instanceof Error ? error.message : 'Falha no envio';
  return message.replace(/[^\s@<>]+@[^\s@<>]+/g, '***').slice(0, 300);
}

/**
 * E-mails do cadastro feito na tela de entrada, sempre pela conta de e-mail da filial do CNPJ:
 * o link de finalizar para quem se cadastrou e o aviso de cadastro novo para o administrador da
 * plataforma. A retenção de 90 dias roda uma vez ao dia, de madrugada. O endereço de quem se cadastrou, o link e a senha
 * da conta não vão para o log.
 */
@Injectable()
export class SignupMailService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;
  private warned = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.MAIL_WORKER === 'off') return;
    this.routines.register('signup_purge', async () => ({ changed: await this.purge() }));
    this.timer = setInterval(() => void this.routines.track('signup_mail', () => this.tick(), (r) => ({ changed: r.sent + r.notices, failed: r.failed })), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /**
   * Uma rodada: os avisos ao administrador da plataforma e os links de
   * finalizar. Nunca lança.
   */
  async tick(): Promise<{ sent: number; failed: number; notices: number }> {
    if (this.running) return { sent: 0, failed: 0, notices: 0 };
    const base = signupLinkBase();
    this.running = true;
    let sent = 0;
    let failed = 0;
    let notices = 0;
    const transports = new Map<string, Transporter>();
    // Filial com a senha recusada nesta rodada: os outros envios dela esperam (sem gastar tentativa).
    const refused = new Set<string>();
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        notices = await this.sendNotices(base, transports, refused);
        if (!base) {
          // Sem o endereço da retaguarda não há link para mandar: os cadastros esperam na fila.
          if (!this.warned) {
            this.warned = true;
            this.logger.pino.warn({ context: 'SignupMailService' }, 'WEB_URL não definida ou inválida: os e-mails de cadastro não saem');
          }
          return;
        }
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
            const transport = await this.transportFor(mail, transports);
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
      failRoutine(error);
    } finally {
      for (const transport of transports.values()) transport.close();
      this.running = false;
    }
    return { sent, failed, notices };
  }

  /** Conexão de envio da filial, uma por rodada. */
  private async transportFor(
    mail: Pick<Claimed, 'branch_id' | 'from_address' | 'smtp_host' | 'smtp_port' | 'encrypted_password'>,
    transports: Map<string, Transporter>,
  ): Promise<Transporter> {
    let transport = transports.get(mail.branch_id);
    if (!transport) {
      const account = { address: mail.from_address, smtp_host: mail.smtp_host, smtp_port: mail.smtp_port, imap_host: '', imap_port: 0 };
      const address = await resolvePublicMailHost(mail.smtp_host);
      transport = nodemailer.createTransport(smtpOptions(account, openMailPassword(mail.branch_id, mail.encrypted_password), address));
      transports.set(mail.branch_id, transport);
    }
    return transport;
  }

  /** Retenção de 90 dias dos dados de quem se cadastrou, uma vez ao dia (rotina signup_purge). O banco decide o que apagar. */
  async purge(): Promise<number> {
    const purged = await runWithContext({ traceId: uuidv7() }, () =>
      this.database.withContext(
        async (client) => (await client.query<{ n: number }>('SELECT app.signup_purge() AS n')).rows[0].n,
        { worker: 'mail' },
      ),
    );
    if (purged > 0) this.logger.pino.info({ context: 'SignupMailService', purged }, 'dados de cadastros antigos removidos');
    return purged;
  }

  /** Avisos de cadastro novo ao administrador da plataforma: um e-mail por filial. Devolve quantos saíram. */
  private async sendNotices(base: string | null, transports: Map<string, Transporter>, refused: Set<string>): Promise<number> {
    const claimed = await this.database.withContext(
      async (client) => (await client.query<ClaimedNotice>('SELECT * FROM app.signup_notice_claim(200)')).rows,
      { worker: 'mail' },
    );
    let sent = 0;
    for (const notice of claimed) {
      let error: string | null = null;
      try {
        const transport = await this.transportFor(notice, transports);
        await transport.sendMail({ from: notice.from_address, to: notice.recipients.join(', '), ...signupNoticeMessage(notice, base) });
        sent += 1;
      } catch (cause) {
        if (mailErrorCode(cause) === 'FA625') {
          refused.add(notice.branch_id);
          this.logger.pino.warn({ context: 'SignupMailService', branchId: notice.branch_id, code: 'FA625' }, 'senha do e-mail da filial recusada');
          await this.database.withContext(
            (client) => client.query('SELECT app.signup_notice_auth_failed($1, $2::uuid[])', [notice.branch_id, notice.ids]),
            { worker: 'mail' },
          );
          continue;
        }
        error = failureText(cause);
        this.logger.pino.warn(
          { context: 'SignupMailService', branchId: notice.branch_id, code: mailErrorCode(cause), errorCode: (cause as { code?: string })?.code },
          'aviso de cadastro novo não enviado',
        );
      }
      await this.database.withContext(
        (client) => client.query('SELECT app.signup_notice_result($1::uuid[], $2, $3)', [notice.ids, error === null, error]),
        { worker: 'mail' },
      );
    }
    return sent;
  }

  private authFailed(mail: Claimed) {
    return this.database.withContext((client) => client.query('SELECT app.mail_auth_failed($1, $2)', [mail.branch_id, mail.id]), { worker: 'mail' });
  }
}
