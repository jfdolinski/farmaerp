import {
  Body as RequestBody,
  Controller,
  Get,
  HttpCode,
  Inject,
  Injectable,
  OnApplicationBootstrap,
  OnModuleDestroy,
  Param,
  Post,
  Put,
  Query,
  Req,
  Res,
  UseGuards,
} from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import type { Request, Response } from 'express';
import { rm, stat } from 'node:fs/promises';
import { finished } from 'node:stream/promises';
import { v7 as uuidv7 } from 'uuid';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { keepUpload, receiveUpload, supportFilePath, supportFilesDir, UploadTooLarge } from './support-files.js';

/** Maior anexo aceito (vídeo); o limite de cada tipo é o banco que confere. */
const MAX_UPLOAD_BYTES = 50 * 1024 * 1024;
const KINDS = new Set(['image', 'audio', 'video']);
/** A tela aberta consulta a cada poucos segundos; várias pessoas da mesma loja saem pelo mesmo IP. */
const POLL = { default: { limit: 3000, ttl: 60_000 } };
const SEND = { default: { limit: 120, ttl: 60_000 } };

/** Posição da última mensagem que a tela já tem (vazio: as mais recentes). */
function afterOf(value?: string): number | null {
  if (value === undefined || value === '') return null;
  if (!/^\d{1,15}$/.test(value)) throw new AppError('FA005');
  return Number(value);
}

/** O texto vai como veio (emoji incluído); vazio e tamanho, o banco confere. */
function bodyText(value: unknown): string {
  if (typeof value !== 'string' || value.length > 8000) throw new AppError('FA593');
  return value;
}

interface Attachment {
  kind: string;
  mime: string;
  size: number;
  duration: number | null;
}

/** Descarta o resto do envio antes de recusar, para quem enviou receber o motivo. */
async function refuse(request: Request, code: string): Promise<never> {
  const declared = Number(request.headers['content-length']);
  if (Number.isSafeInteger(declared) && declared <= 2 * MAX_UPLOAD_BYTES && !request.readableEnded) {
    request.resume();
    await finished(request).catch(() => undefined);
  }
  throw new AppError(code);
}

/** Tipo, tamanho e duração declarados no envio do anexo. */
async function attachmentOf(request: Request, kind?: string, duration?: string): Promise<Attachment> {
  const mime = String(request.headers['content-type'] ?? '').split(';')[0].trim().toLowerCase();
  const size = Number(request.headers['content-length']);
  if (!kind || !KINDS.has(kind) || mime === '') return refuse(request, 'FA594');
  if (!Number.isSafeInteger(size) || size < 1) return refuse(request, 'FA005');
  if (size > MAX_UPLOAD_BYTES) return refuse(request, 'FA595');
  if (duration !== undefined && duration !== '' && !/^\d{1,5}$/.test(duration)) return refuse(request, 'FA005');
  return { kind, mime, size, duration: duration ? Number(duration) : null };
}

@Injectable()
export class SupportService {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  run<T = unknown>(sql: string, params: unknown[] = []): Promise<T> {
    return this.database.withContext(async (client) => (await client.query<{ result: T }>(sql, params)).rows[0].result);
  }

  /**
   * Recebe o anexo e grava a mensagem. A permissão e o tamanho são conferidos antes de ler o
   * arquivo; o arquivo só fica guardado depois que a mensagem entrou.
   */
  async upload(request: Request, conversationId: string | null, kind: string | undefined, duration: string | undefined, store: (file: Attachment & { sha256: string }) => Promise<unknown>) {
    const declared = await attachmentOf(request, kind, duration);
    try {
      await this.run('SELECT app.check_support_attachment($1, $2, $3, $4, $5) AS result', [
        conversationId, declared.kind, declared.mime, declared.size, declared.duration,
      ]);
    } catch (error) {
      await refuse(request, 'FA005').catch(() => undefined);
      throw error;
    }
    const dir = supportFilesDir();
    if (!dir) return refuse(request, 'FA599');
    let received: { path: string; size: number; sha256: string };
    try {
      received = await receiveUpload(request, dir, declared.size);
    } catch (error) {
      if (error instanceof UploadTooLarge) return refuse(request, 'FA595');
      throw new AppError('FA599');
    }
    if (received.size !== declared.size) {
      await rm(received.path, { force: true });
      throw new AppError('FA005');
    }
    let message: unknown;
    try {
      message = await store({ ...declared, sha256: received.sha256 });
    } catch (error) {
      await rm(received.path, { force: true });
      throw error;
    }
    try {
      await keepUpload(received.path, dir, (message as { id: string }).id);
    } catch {
      // A mensagem entrou sem o arquivo: quem enviou tenta de novo com o mesmo identificador.
      await rm(received.path, { force: true });
      throw new AppError('FA599');
    }
    return message;
  }

  /** Entrega o arquivo a quem participa da conversa (o banco confere), com suporte a trechos (vídeo). */
  async download(messageId: string, response: Response): Promise<void> {
    const file = await this.run<{ mime: string }>('SELECT app.support_message_file($1) AS result', [requireUuid(messageId)]);
    const dir = supportFilesDir();
    const path = dir ? supportFilePath(dir, messageId) : null;
    if (!path || !(await stat(path).then((info) => info.isFile(), () => false))) throw new AppError('FA596');
    await new Promise<void>((resolve, reject) => {
      response.sendFile(
        path,
        { headers: { 'Content-Type': file.mime, 'Cache-Control': 'private, max-age=86400', 'X-Content-Type-Options': 'nosniff' }, lastModified: false },
        (error) => (error && !response.headersSent ? reject(new AppError('FA596')) : resolve()),
      );
    });
  }
}

/**
 * Chat de suporte no app do funcionário: a conversa da pessoa com a plataforma. Permissão, fila e
 * situação da conversa ficam no banco.
 */
@Controller('staff-app/support')
@UseGuards(SessionGuard)
export class StaffSupportController {
  constructor(@Inject(SupportService) private readonly support: SupportService) {}

  /** Mensagens do suporte ainda não lidas (selo do atalho). */
  @Get('unread')
  @Throttle(POLL)
  async unread() {
    return { unread: await this.support.run('SELECT app.support_chat_unread() AS result') };
  }

  /** A conversa: situação e mensagens depois da posição dada. Com read=1, a tela está aberta. */
  @Get()
  @Throttle(POLL)
  chat(@Query('after') after?: string, @Query('read') read?: string) {
    return this.support.run('SELECT app.support_chat($1, $2) AS result', [afterOf(after), read === '1']);
  }

  @Post('messages')
  @HttpCode(200)
  @Throttle(SEND)
  send(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.support.run('SELECT app.send_support_message($1, $2, $3, NULL, NULL, NULL, NULL) AS result', [
      requireUuid(body.id), 'text', bodyText(body.body),
    ]);
  }

  /** Imagem, áudio ou vídeo: o corpo é o arquivo; o tipo vem no Content-Type. */
  @Put('messages/:id/file')
  @Throttle(SEND)
  attach(@Param('id') id: string, @Req() request: Request, @Query('kind') kind?: string, @Query('duration') duration?: string) {
    const messageId = requireUuid(id);
    return this.support.upload(request, null, kind, duration, (file) =>
      this.support.run('SELECT app.send_support_message($1, $2, $3, $4, $5, $6, $7) AS result', [
        messageId, file.kind, '', file.mime, file.size, file.sha256, file.duration,
      ]),
    );
  }

  @Get('messages/:id/file')
  file(@Param('id') id: string, @Res() response: Response) {
    return this.support.download(id, response);
  }
}

/** Atendimento do suporte na retaguarda da plataforma: a fila e as conversas. Só o administrador da plataforma. */
@Controller('platform/support')
@UseGuards(SessionGuard)
export class PlatformSupportController {
  constructor(@Inject(SupportService) private readonly support: SupportService) {}

  @Get('queue')
  @Throttle(POLL)
  queue() {
    return this.support.run('SELECT app.support_queue() AS result');
  }

  @Get('conversations/:id')
  @Throttle(POLL)
  conversation(@Param('id') id: string, @Query('after') after?: string, @Query('read') read?: string) {
    return this.support.run('SELECT app.support_conversation($1, $2, $3) AS result', [requireUuid(id), afterOf(after), read === '1']);
  }

  private async change(name: 'take' | 'release' | 'close', id: string) {
    await this.support.run(`SELECT app.${name}_support_conversation($1) AS result`, [requireUuid(id)]);
    return { status: 'ok' };
  }

  @Post('conversations/:id/take')
  @HttpCode(200)
  take(@Param('id') id: string) {
    return this.change('take', id);
  }

  @Post('conversations/:id/release')
  @HttpCode(200)
  release(@Param('id') id: string) {
    return this.change('release', id);
  }

  @Post('conversations/:id/close')
  @HttpCode(200)
  close(@Param('id') id: string) {
    return this.change('close', id);
  }

  @Post('conversations/:id/messages')
  @HttpCode(200)
  @Throttle(SEND)
  reply(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.support.run('SELECT app.reply_support_message($1, $2, $3, $4, NULL, NULL, NULL, NULL) AS result', [
      requireUuid(id), requireUuid(body.id), 'text', bodyText(body.body),
    ]);
  }

  @Put('conversations/:id/messages/:messageId/file')
  @Throttle(SEND)
  attach(
    @Param('id') id: string,
    @Param('messageId') rawMessageId: string,
    @Req() request: Request,
    @Query('kind') kind?: string,
    @Query('duration') duration?: string,
  ) {
    const conversationId = requireUuid(id);
    const messageId = requireUuid(rawMessageId);
    return this.support.upload(request, conversationId, kind, duration, (file) =>
      this.support.run('SELECT app.reply_support_message($1, $2, $3, $4, $5, $6, $7, $8) AS result', [
        conversationId, messageId, file.kind, '', file.mime, file.size, file.sha256, file.duration,
      ]),
    );
  }

  @Get('messages/:id/file')
  file(@Param('id') id: string, @Res() response: Response) {
    return this.support.download(id, response);
  }
}

/** A rotina dos anexos confere de hora em hora. */
const TICK_MS = 60 * 60 * 1000;

/** Guarda de 10 dias: tira do disco os arquivos vencidos e marca as mensagens como "anexo expirado". */
@Injectable()
export class SupportFilesService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private first: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.SUPPORT_WORKER === 'off') return;
    this.first = setTimeout(() => void this.tick(), 60_000);
    this.first.unref();
    this.timer = setInterval(() => void this.tick(), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
    if (this.first) clearTimeout(this.first);
  }

  private query<T>(sql: string, params: unknown[] = []): Promise<T> {
    return this.database.withContext(async (client) => (await client.query<{ result: T }>(sql, params)).rows[0].result, { worker: 'support' });
  }

  /** Uma passada: quantos arquivos saíram. Nunca lança. */
  async tick(): Promise<number> {
    if (this.running) return 0;
    this.running = true;
    try {
      return await runWithContext({ traceId: uuidv7() }, async () => {
        const dir = supportFilesDir();
        if (!dir) return 0;
        const expired = await this.query<{ id: string }[]>('SELECT app.support_files_to_expire() AS result');
        const removed: string[] = [];
        for (const { id } of expired) {
          // Arquivo que já não existe conta como tirado.
          await rm(supportFilePath(dir, id), { force: true });
          removed.push(id);
        }
        if (removed.length === 0) return 0;
        return this.query<number>('SELECT app.mark_support_files_removed($1) AS result', [removed]);
      });
    } catch (error) {
      this.logger.pino.error({ context: 'SupportFilesService', err: error }, 'falha ao expirar os anexos do suporte');
      return 0;
    } finally {
      this.running = false;
    }
  }
}
