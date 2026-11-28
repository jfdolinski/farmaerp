import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, UseGuards } from '@nestjs/common';
import { ImapFlow, ImapFlowOptions } from 'imapflow';
import nodemailer, { TransportOptions } from 'nodemailer';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { open, seal } from '../fiscal/secret-box.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { assertMailHostName, resolvePublicMailHost } from './mail-host.js';

/** Conta de e-mail da filial como a API usa (a senha já aberta só na memória, nunca no log). */
export interface MailAccount {
  address: string;
  smtp_host: string;
  smtp_port: number;
  imap_host: string;
  imap_port: number;
}

/** Contexto da cifra: a senha de uma filial, copiada para outra linha, não abre. */
export const mailPasswordContext = (branchId: string) => `branch-mail:${branchId}`;

export function openMailPassword(branchId: string, sealed: Buffer): string {
  return open(sealed, mailPasswordContext(branchId)).toString('utf8');
}

/** Só no teste, com os servidores falsos locais: sem TLS. */
const testPlain = () => process.env.MAIL_TEST_PLAIN === '1' && process.env.NODE_ENV !== 'production';

/** Envio (SMTP): porta 465 com TLS direto; as outras exigem STARTTLS (a senha nunca vai aberta). */
export function smtpOptions(account: MailAccount, password: string, address = account.smtp_host): TransportOptions {
  const plain = testPlain();
  return {
    host: address,
    tls: { servername: account.smtp_host },
    port: account.smtp_port,
    secure: account.smtp_port === 465,
    requireTLS: account.smtp_port !== 465 && !plain,
    ignoreTLS: plain,
    auth: { user: account.address, pass: password },
    connectionTimeout: 20_000,
    greetingTimeout: 20_000,
    socketTimeout: 30_000,
  };
}

/** Leitura (IMAP): porta 993 com TLS direto; as outras exigem STARTTLS. Sem log da biblioteca. */
export function imapOptions(account: MailAccount, password: string, extra: Partial<ImapFlowOptions> = {}, address = account.imap_host): ImapFlowOptions {
  const plain = testPlain();
  return {
    host: address,
    servername: account.imap_host,
    port: account.imap_port,
    secure: account.imap_port === 993 && !plain,
    // Opção da biblioteca fora dos tipos: exige o STARTTLS fora da 993.
    ...({ doSTARTTLS: account.imap_port !== 993 && !plain } as object),
    auth: { user: account.address, pass: password },
    logger: false,
    connectionTimeout: 20_000,
    greetingTimeout: 20_000,
    socketTimeout: 60_000,
    disableAutoIdle: true,
    ...extra,
  };
}

/** Erro de usuário ou senha (FA625), de conexão (FA626) ou servidor interno recusado (FA627). */
export function mailErrorCode(error: unknown): 'FA625' | 'FA626' | 'FA627' {
  if (error instanceof AppError && error.code === 'FA627') return 'FA627';
  const e = error as { authenticationFailed?: boolean; code?: string; responseCode?: number; serverResponseCode?: string } | null;
  if (e?.authenticationFailed || e?.code === 'EAUTH' || e?.responseCode === 535 || e?.serverResponseCode === 'AUTHENTICATIONFAILED') return 'FA625';
  return 'FA626';
}

const ADDRESS = /^[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}$/;
const HOST = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$/;

function textField(body: Record<string, unknown>, field: string, pattern: RegExp, max: number): string {
  const value = body[field];
  if (typeof value !== 'string') throw new AppError('FA005');
  const text = value.trim().toLowerCase();
  if (text.length === 0 || text.length > max || !pattern.test(text)) throw new AppError('FA622');
  return text;
}
function portField(body: Record<string, unknown>, field: string): number {
  const value = body[field];
  if (typeof value !== 'number' || !Number.isInteger(value)) throw new AppError('FA005');
  if (value < 1 || value > 65535) throw new AppError('FA622');
  return value;
}
function flagField(body: Record<string, unknown>, field: string): boolean {
  const value = body[field] ?? false;
  if (typeof value !== 'boolean') throw new AppError('FA005');
  return value;
}

/** E-mail das filiais na retaguarda: conta, senha (cifrada aqui) e teste de conexão. Regras no banco. */
@Controller('admin/mail/accounts')
@UseGuards(SessionGuard)
export class MailAccountController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
  ) {}

  @Get()
  list() {
    return this.database.withContext(async (client) => (await client.query<{ x: unknown }>('SELECT app.branch_mail_accounts() AS x')).rows[0].x);
  }

  @Post(':branchId')
  @HttpCode(200)
  async save(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const data = {
      address: textField(body, 'address', ADDRESS, 254),
      smtp_host: textField(body, 'smtpHost', HOST, 253),
      smtp_port: portField(body, 'smtpPort'),
      imap_host: textField(body, 'imapHost', HOST, 253),
      imap_port: portField(body, 'imapPort'),
      send_corrections: flagField(body, 'sendCorrections'),
      fetch_invoices: flagField(body, 'fetchInvoices'),
      send_purchases: flagField(body, 'sendPurchases'),
    };
    assertMailHostName(data.smtp_host);
    assertMailHostName(data.imap_host);
    const id = requireUuid(branchId);
    await this.database.withContext((client) => client.query('SELECT app.save_branch_mail_account($1, $2::jsonb)', [id, JSON.stringify(data)]));
    return { saved: true };
  }

  /** Senha de app: o Google mostra em grupos de 4 com espaços; os espaços saem. */
  @Post(':branchId/password')
  @HttpCode(200)
  async password(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const value = asBody(rawBody).password;
    if (typeof value !== 'string') throw new AppError('FA005');
    const password = value.replace(/\s+/g, '');
    if (password.length === 0 || password.length > 200) throw new AppError('FA622');
    const id = requireUuid(branchId);
    const sealed = seal(Buffer.from(password, 'utf8'), mailPasswordContext(id));
    await this.database.withContext((client) => client.query('SELECT app.set_branch_mail_password($1, $2)', [id, sealed]));
    return { saved: true };
  }

  /** Entra no envio (SMTP) e na leitura (IMAP) e grava o resultado. Falha volta como código do catálogo. */
  @Post(':branchId/test')
  @HttpCode(200)
  async test(@Param('branchId') branchId: string) {
    const id = requireUuid(branchId);
    const account = await this.database.withContext(
      async (client) =>
        (await client.query<MailAccount & { encrypted_password: Buffer | null }>('SELECT * FROM app.branch_mail_test_context($1)', [id])).rows[0],
    );
    if (!account.encrypted_password) throw new AppError('FA623');
    const password = openMailPassword(id, account.encrypted_password);
    let code: 'FA625' | 'FA626' | 'FA627' | null = null;
    let step: 'smtp' | 'imap' = 'smtp';
    let transport: ReturnType<typeof nodemailer.createTransport> | null = null;
    try {
      transport = nodemailer.createTransport(smtpOptions(account, password, await resolvePublicMailHost(account.smtp_host)));
      await transport.verify();
      step = 'imap';
      const imap = new ImapFlow(imapOptions(account, password, { verifyOnly: true }, await resolvePublicMailHost(account.imap_host)));
      await imap.connect();
    } catch (error) {
      code = mailErrorCode(error);
      // Só o código e a etapa: nem endereço nem senha vão para o log.
      this.logger.pino.warn({ context: 'MailAccountController', branchId: id, step, code, errorCode: (error as { code?: string })?.code }, 'teste do e-mail da filial falhou');
    } finally {
      transport?.close();
    }
    await this.database.withContext((client) => client.query('SELECT app.record_branch_mail_test($1, $2, $3)', [id, code === null, code]));
    return { ok: code === null, code, step: code === null ? null : step };
  }
}
