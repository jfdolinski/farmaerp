import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService, DbClient } from '../database.service.js';
import { appEnvironment } from '../config/environment.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { readAuthorizedNfe, sha256 } from '../purchases/nfe-xml.js';
import { AttachmentTooBig, MAX_ARCHIVE_BYTES, MAX_XML_BYTES, xmlFromAttachment } from './mail-attachments.js';
import { imapOptions, mailErrorCode, openMailPassword } from './mail-account.js';
import { resolvePublicMailHost } from './mail-host.js';
import { Mailbox, MailMessage, openImapMailbox } from './mailbox.js';

/** A rotina olha a cada minuto quais caixas estão na hora (o banco marca 15 minutos por conta). */
const TICK_MS = 60_000;
/** Por conta e rodada: até 30 mensagens; o resto fica para a próxima. */
const MAX_MESSAGES = 30;
/** Primeira leitura (ou caixa nova): só as mensagens dos últimos 30 dias. */
const LOOKBACK_DAYS = 30;

interface ClaimedInbox {
  account_id: string;
  branch_id: string;
  address: string;
  imap_host: string;
  imap_port: number;
  encrypted_password: Buffer;
  uid_validity: string | null;
  last_uid: string;
}

type Outcome = 'imported' | 'duplicate' | 'ignored' | 'problem';

/** Código do catálogo de um erro da API ou do banco. */
const catalogCodeOf = (error: unknown): string | null => {
  const code = error instanceof AppError ? error.code : (error as { code?: unknown } | null)?.code;
  return typeof code === 'string' && /^FA[0-9]{3}$/.test(code) ? code : null;
};

/**
 * Leitura da caixa de entrada da filial: importa os XML de NF-e anexados (soltos ou compactados)
 * com origem e-mail, só os destinados à própria filial, e marca como lida a mensagem de onde saiu
 * alguma nota. Endereços, remetentes e assuntos nunca vão para o log.
 */
@Injectable()
export class MailInboxService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;
  /** Abre a caixa; os testes trocam por uma caixa em memória. */
  openMailbox: (account: ClaimedInbox, password: string) => Promise<Mailbox> = async (account, password) =>
    openImapMailbox(imapOptions({ ...account, smtp_host: '', smtp_port: 0 }, password, {}, await resolvePublicMailHost(account.imap_host)));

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

  private worker<T>(fn: (client: DbClient) => Promise<T>): Promise<T> {
    return this.database.withContext(fn, { worker: 'mail' });
  }

  /** Uma rodada. Nunca lança: o erro de uma conta não para as outras. */
  async tick(): Promise<void> {
    if (this.running) return;
    this.running = true;
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        const accounts = await this.worker(async (client) =>
          (await client.query<ClaimedInbox>('SELECT * FROM app.mail_claim_inboxes(5)')).rows,
        );
        for (const account of accounts) await this.readAccount(account);
      });
    } catch (error) {
      this.logger.pino.error({ context: 'MailInboxService', err: error }, 'rodada da leitura de e-mail falhou');
    } finally {
      this.running = false;
    }
  }

  private async readAccount(account: ClaimedInbox): Promise<void> {
    let code: string | null = null;
    let mailbox: Mailbox | null = null;
    try {
      mailbox = await this.openMailbox(account, openMailPassword(account.branch_id, account.encrypted_password));
      const { uidValidity, uidNext } = await mailbox.open();
      const fresh = account.uid_validity !== uidValidity;
      const since = new Date(Date.now() - LOOKBACK_DAYS * 86_400_000);
      const uids = (await mailbox.uidsAfter(fresh ? null : Number(account.last_uid), since)).slice(0, MAX_MESSAGES);
      if (fresh) {
        // Caixa nova: começa logo antes da primeira mensagem da janela (ou do fim, se não há nenhuma).
        await this.cursor(account, uidValidity, uids.length > 0 ? uids[0] - 1 : Math.max(uidNext - 1, 0));
      }
      for (const message of await mailbox.messages(uids)) {
        await this.readMessage(account, uidValidity, mailbox, message);
        await this.cursor(account, uidValidity, message.uid);
      }
    } catch (error) {
      code = mailErrorCode(error);
      this.logger.pino.warn({ context: 'MailInboxService', branchId: account.branch_id, code }, 'leitura da caixa de e-mail falhou');
    } finally {
      await mailbox?.close().catch(() => undefined);
      await this.worker((client) => client.query('SELECT app.mail_finish_inbox($1, $2)', [account.account_id, code])).catch(
        (error: unknown) => this.logger.pino.error({ context: 'MailInboxService', branchId: account.branch_id, err: error }, 'fim da leitura não gravado'),
      );
    }
  }

  private cursor(account: ClaimedInbox, uidValidity: string, uid: number) {
    return this.worker((client) => client.query('SELECT app.mail_inbox_cursor($1, $2, $3)', [account.account_id, uidValidity, uid]));
  }

  /** Uma mensagem: baixa os anexos, importa cada XML e registra o resultado. Sem anexo útil, nada fica. */
  private async readMessage(account: ClaimedInbox, uidValidity: string, mailbox: Mailbox, message: MailMessage): Promise<void> {
    const xmls: Buffer[] = [];
    let problem: string | null = null;
    for (const attachment of message.attachments) {
      const limit = attachment.kind === 'xml' ? MAX_XML_BYTES : MAX_ARCHIVE_BYTES;
      // O tamanho da estrutura vem codificado (base64 cresce cerca de 37%).
      if (attachment.size > limit * 1.4) {
        problem ??= 'FA650';
        continue;
      }
      // Falha de conexão no download para a leitura sem avançar: a mensagem é lida de novo depois.
      const content = await mailbox.download(message.uid, attachment.part, limit);
      try {
        if (!content) throw new AttachmentTooBig('anexo grande demais');
        xmls.push(...(await xmlFromAttachment(content, attachment.kind, attachment.name)));
      } catch (error) {
        problem ??= error instanceof AttachmentTooBig ? 'FA650' : 'FA651';
        this.logger.pino.warn({ context: 'MailInboxService', branchId: account.branch_id, uid: message.uid, kind: attachment.kind, err: error }, 'anexo do e-mail não lido');
      }
    }
    if (xmls.length === 0 && !problem) return;

    const invoiceIds: string[] = [];
    let imported = 0;
    let duplicates = 0;
    let ignored: string | null = null;
    for (const xml of xmls) {
      try {
        const text = xml.toString('utf8');
        const { detail: _detail, ...data } = readAuthorizedNfe(text);
        const result = await this.worker(async (client) =>
          (await client.query<{ r: { id: string; duplicate: boolean } }>(
            'SELECT app.mail_import_invoice($1, $2::jsonb, $3, $4, $5) AS r',
            [account.account_id, JSON.stringify(data), text, sha256(text), appEnvironment() !== 'production'],
          )).rows[0].r,
        );
        invoiceIds.push(result.id);
        if (result.duplicate) duplicates += 1;
        else imported += 1;
      } catch (error) {
        ignored ??= catalogCodeOf(error) ?? 'FA930';
        this.logger.pino.info({ context: 'MailInboxService', branchId: account.branch_id, uid: message.uid, code: catalogCodeOf(error) }, 'XML do e-mail não importado');
      }
    }
    const outcome: Outcome = imported > 0 ? 'imported' : duplicates > 0 ? 'duplicate' : problem && !ignored ? 'problem' : 'ignored';
    await this.worker((client) =>
      client.query('SELECT app.mail_record_message($1, $2, $3, $4, $5, $6, $7, $8::uuid[], $9)', [
        account.account_id, uidValidity, message.uid, message.receivedAt, outcome, xmls.length, imported, invoiceIds,
        outcome === 'imported' || outcome === 'duplicate' ? (ignored ?? problem) : (problem ?? ignored),
      ]),
    );
    // Só a mensagem de onde saiu nota fica como lida (depois de gravada).
    if (imported + duplicates > 0) await mailbox.markSeen(message.uid);
  }
}
