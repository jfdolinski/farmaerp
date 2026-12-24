import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import nodemailer, { Transporter } from 'nodemailer';
import { stat } from 'node:fs/promises';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService } from '../database.service.js';
import { mailErrorCode, openMailPassword, smtpOptions } from '../mail/mail-account.js';
import { resolvePublicMailHost } from '../mail/mail-host.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { failRoutine, RoutineCounts, RoutineLog } from '../routines/routine-log.js';
import { xmlExportDir, xmlExportFile } from '../xml-export/xml-export.service.js';

/** A fila de envio ao contador é conferida a cada 2 minutos. */
const TICK_MS = 2 * 60 * 1000;
/** Envios por rodada (cada um pode ter várias partes de até 15 MB). */
const PER_TICK = 5;
const WORKER = { worker: 'mail' };

interface Claimed {
  id: string;
  export_id: string;
  company_name: string;
  /** Primeiro dia do mês enviado (AAAA-MM-DD). */
  period: string;
  to_addresses: string[];
  parts: number;
  parts_sent: number;
  documents: number;
  file_names: string[];
  branch_id: string;
  from_address: string;
  smtp_host: string;
  smtp_port: number;
  encrypted_password: Buffer;
}

/** O arquivo da exportação não está mais no disco (servidor sem volume ou nova publicação). */
class FileGone extends Error {}

/** Motivo curto para a tela, sem endereços. */
function failureText(error: unknown): string {
  if (error instanceof FileGone) return 'O arquivo dos XML não está mais no servidor; envie de novo';
  if (mailErrorCode(error) === 'FA625') return 'O servidor de e-mail da filial recusou o usuário ou a senha';
  if (mailErrorCode(error) === 'FA627') return 'O servidor de e-mail da filial não é permitido';
  const message = error instanceof Error ? error.message : 'Falha no envio';
  return message.replace(/[^\s@<>]+@[^\s@<>]+/g, '***').slice(0, 300);
}

/** "11/2026" a partir de "2026-11-01". */
export const monthLabel = (period: string) => `${period.slice(5, 7)}/${period.slice(0, 4)}`;

/** Assunto e texto do e-mail de uma parte. */
export function accountantMessage(mail: Pick<Claimed, 'company_name' | 'period' | 'parts' | 'documents'>, part: number): { subject: string; text: string } {
  const month = monthLabel(mail.period);
  const many = mail.parts > 1;
  const lines = [
    'Olá,',
    '',
    `Seguem em anexo os XML dos documentos fiscais de ${mail.company_name} referentes a ${month}.`,
    many
      ? `O arquivo foi dividido em ${mail.parts} partes, uma em cada e-mail. Esta é a parte ${part} de ${mail.parts}; cada parte abre sozinha.`
      : `São ${mail.documents} ${mail.documents === 1 ? 'documento' : 'documentos'}.`,
    ...(many ? [`No total são ${mail.documents} documentos.`] : []),
    'Dentro do arquivo há uma pasta para cada filial (CNPJ) e a planilha resumo.csv com a lista dos documentos.',
    '',
    'Mensagem automática do Suri. Em caso de dúvida, fale com a farmácia.',
  ];
  return { subject: `XML fiscais de ${month} - ${mail.company_name}${many ? ` (parte ${part} de ${mail.parts})` : ''}`, text: lines.join('\n') };
}

/**
 * Envio dos XML ao contador. Duas rotinas:
 * - accountant_xml (diária, de madrugada): no dia configurado em cada empresa, o banco cria o envio
 *   do mês anterior (e a exportação de XML que o alimenta);
 * - accountant_mail (contínua): quando o arquivo fica pronto, manda um e-mail por parte pela conta
 *   de e-mail de uma filial da empresa e grava o resultado.
 * Endereços, senha e dados do contador não vão para o log.
 */
@Injectable()
export class AccountantService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.MAIL_WORKER === 'off') return;
    this.routines.register('accountant_xml', () => this.runDue());
    this.timer = setInterval(() => void this.routines.track('accountant_mail', () => this.tick(), (r) => ({ changed: r.sent, failed: r.failed })), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  private query<T>(sql: string, params: unknown[] = []): Promise<T[]> {
    return this.database.withContext(async (client) => (await client.query(sql, params)).rows as T[], WORKER);
  }

  /** Rotina do dia: cria os envios do mês anterior das empresas que chegaram ao dia configurado. */
  async runDue(now: Date = new Date()): Promise<RoutineCounts> {
    return runWithContext({ traceId: uuidv7() }, async () => {
      const [{ x }] = await this.query<{ x: RoutineCounts }>('SELECT app.accountant_run_due($1) AS x', [now]);
      if ((x.read ?? 0) > 0) this.logger.pino.info({ context: 'AccountantService', ...x }, 'envios de XML ao contador criados');
      return x;
    });
  }

  /** Uma rodada da fila de e-mail. Nunca lança. */
  async tick(): Promise<{ sent: number; failed: number }> {
    if (this.running) return { sent: 0, failed: 0 };
    this.running = true;
    let sent = 0;
    let failed = 0;
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        for (let round = 0; round < PER_TICK; round += 1) {
          const [mail] = await this.query<Claimed>('SELECT * FROM app.accountant_dispatch_claim()');
          if (!mail) break;
          const error = await this.send(mail);
          if (error === null) sent += 1;
          else failed += 1;
          await this.query('SELECT app.accountant_dispatch_result($1, $2, $3)', [mail.id, error === null, error]);
        }
        if (sent + failed > 0) this.logger.pino.info({ context: 'AccountantService', sent, failed }, 'envios de XML ao contador');
      });
    } catch (error) {
      this.logger.pino.error({ context: 'AccountantService', err: error }, 'falha na rotina de envio ao contador');
      failRoutine(error);
    } finally {
      this.running = false;
    }
    return { sent, failed };
  }

  /** Manda as partes que faltam, um e-mail por parte. Devolve o motivo da falha ou null. */
  private async send(mail: Claimed): Promise<string | null> {
    let transport: Transporter | null = null;
    try {
      const dir = xmlExportDir();
      const account = { address: mail.from_address, smtp_host: mail.smtp_host, smtp_port: mail.smtp_port, imap_host: '', imap_port: 0 };
      const address = await resolvePublicMailHost(mail.smtp_host);
      transport = nodemailer.createTransport(smtpOptions(account, openMailPassword(mail.branch_id, mail.encrypted_password), address));
      for (let part = mail.parts_sent + 1; part <= mail.parts; part += 1) {
        const path = xmlExportFile(dir, mail.export_id, part);
        const info = await stat(path).catch(() => null);
        if (!info?.isFile()) throw new FileGone();
        await transport.sendMail({
          from: mail.from_address,
          to: mail.to_addresses,
          ...accountantMessage(mail, part),
          attachments: [{ filename: mail.file_names[part - 1], path, contentType: 'application/zip' }],
        });
        await this.query('SELECT app.accountant_dispatch_progress($1, $2)', [mail.id, part]);
      }
      return null;
    } catch (cause) {
      const code = cause instanceof FileGone ? 'FA421' : mailErrorCode(cause);
      this.logger.pino.warn(
        { context: 'AccountantService', dispatchId: mail.id, branchId: mail.branch_id, code, errorCode: (cause as { code?: string })?.code },
        'XML não enviados ao contador',
      );
      // Senha recusada: a conta da filial para (envio e leitura) até ser corrigida na retaguarda.
      if (code === 'FA625') await this.query('SELECT app.mail_auth_failed($1, NULL)', [mail.branch_id]).catch(() => undefined);
      return failureText(cause);
    } finally {
      transport?.close();
    }
  }
}
