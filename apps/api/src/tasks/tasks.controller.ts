import {
  Body as RequestBody, Controller, Get, HttpCode, Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy, Param, Post, Put, Query, Req, Res, UseGuards,
} from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import type { Request, Response } from 'express';
import { finished } from 'node:stream/promises';
import { v7 as uuidv7 } from 'uuid';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid, type Body } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { receiveUpload, UploadTooLarge } from '../support/support-files.js';
import { dropTaskFile, keepTaskFile, taskFileExists, taskFilePath, taskFilesDir } from './task-files.js';
import { failRoutine, RoutineLog } from '../routines/routine-log.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const STATUSES = new Set(['all', 'open', 'late', 'done', 'cancelled']);
const KINDS = new Set(['photo', 'video', 'audio']);
/** Maior anexo aceito (vídeo); o limite de cada tipo é o banco que confere. */
const MAX_UPLOAD_BYTES = 100 * 1024 * 1024;
/** A tela aberta consulta de tempos em tempos; várias pessoas da mesma loja saem pelo mesmo IP. */
const POLL = { default: { limit: 3000, ttl: 60_000 } };
const WRITE = { default: { limit: 300, ttl: 60_000 } };
/** A rotina olha a cada 20 segundos se chegou a hora de alguma tarefa (a menor frequência é o minuto). */
const TICK_MS = 20_000;

/** Descarta o resto do envio antes de recusar, para quem enviou receber o motivo. */
async function refuse(request: Request, code: string): Promise<never> {
  const declared = Number(request.headers['content-length']);
  if (Number.isSafeInteger(declared) && declared <= 2 * MAX_UPLOAD_BYTES && !request.readableEnded) {
    request.resume();
    await finished(request).catch(() => undefined);
  }
  throw new AppError(code);
}

@Injectable()
export class TasksService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.TASK_WORKER === 'off') return;
    this.timer = setInterval(() => void this.routines.track('tasks', () => this.tick(), (n) => ({ changed: n ?? 0 })), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /** Uma rodada: quantas tarefas nasceram. Nunca lança. TASK_WORKER=off desliga. */
  async tick(): Promise<number | null> {
    if (this.running) return null;
    this.running = true;
    try {
      return await runWithContext({ traceId: uuidv7() }, async () => {
        const generated = await this.database.withContext(
          async (client) => (await client.query<{ n: number }>('SELECT app.generate_tasks() AS n')).rows[0].n,
          { worker: 'tasks' },
        );
        if (generated > 0) this.logger.pino.info({ context: 'TasksService', generated }, 'tarefas geradas');
        return generated;
      });
    } catch (error) {
      this.logger.pino.error({ context: 'TasksService', err: error }, 'falha na geração das tarefas');
      failRoutine(error);
      return null;
    } finally {
      this.running = false;
    }
  }

  run<T = unknown>(sql: string, params: unknown[] = []): Promise<T> {
    return this.database.withContext(async (client) => (await client.query<{ x: T }>(sql, params)).rows[0].x);
  }

  /**
   * Recebe o anexo da tarefa. A tarefa, o tipo e o tamanho são conferidos antes de ler o arquivo; o
   * registro só entra depois de o arquivo chegar inteiro, e o arquivo só fica se o registro entrou.
   */
  async upload(request: Request, taskId: string, kind: string | undefined): Promise<{ id: string }> {
    const mime = String(request.headers['content-type'] ?? '').split(';')[0].trim().toLowerCase();
    const size = Number(request.headers['content-length']);
    if (!kind || !KINDS.has(kind) || mime === '' || !Number.isSafeInteger(size) || size < 1 || size > MAX_UPLOAD_BYTES) return refuse(request, 'FA280');
    try {
      await this.run('SELECT app.check_task_file($1, $2, $3, $4) AS x', [taskId, kind, mime, size]);
    } catch (error) {
      await refuse(request, 'FA280').catch(() => undefined);
      throw error;
    }
    const dir = taskFilesDir();
    if (!dir) return refuse(request, 'FA282');
    let received: { path: string; size: number; sha256: string };
    try {
      received = await receiveUpload(request, dir, size);
    } catch (error) {
      if (error instanceof UploadTooLarge) return refuse(request, 'FA280');
      throw new AppError('FA282');
    }
    if (received.size !== size) {
      await dropTaskFile(received.path);
      throw new AppError('FA280');
    }
    let file: { id: string };
    try {
      file = await this.run<{ id: string }>('SELECT app.add_task_file($1, $2, $3, $4, $5) AS x', [taskId, kind, mime, size, received.sha256]);
    } catch (error) {
      await dropTaskFile(received.path);
      throw error;
    }
    try {
      await keepTaskFile(received.path, dir, file.id);
    } catch {
      // O registro entrou sem o arquivo: tira o registro para a pessoa enviar de novo.
      await dropTaskFile(received.path);
      await this.run('SELECT app.remove_task_file($1) AS x', [file.id]).catch(() => undefined);
      throw new AppError('FA282');
    }
    return file;
  }

  /** Entrega o anexo a quem pode ver a tarefa (o banco confere), com suporte a trechos (vídeo). */
  async download(fileId: string, response: Response): Promise<void> {
    const file = await this.run<{ content_type: string }>('SELECT app.task_file_info($1) AS x', [fileId]);
    const dir = taskFilesDir();
    const path = dir ? taskFilePath(dir, fileId) : null;
    if (!path || !(await taskFileExists(path))) throw new AppError('FA006');
    await new Promise<void>((resolve, reject) => {
      response.sendFile(
        path,
        {
          headers: {
            'Content-Type': file.content_type, 'Content-Disposition': 'inline', 'Cache-Control': 'private, max-age=86400',
            'X-Content-Type-Options': 'nosniff', 'Content-Security-Policy': "sandbox; default-src 'none'",
          },
          lastModified: false,
        },
        (error) => (error && !response.headersSent ? reject(new AppError('FA006')) : resolve()),
      );
    });
  }
}

/** O que a pessoa preencheu: answers {id do item: valor} e note. O banco confere contra o checklist. */
function progressOf(rawBody: unknown): Body {
  const body = asBody(rawBody ?? {});
  const answers = body.answers ?? {};
  if (answers === null || typeof answers !== 'object' || Array.isArray(answers) || Object.keys(answers).length > 50) throw new AppError('FA281');
  if (body.note !== undefined && body.note !== null && (typeof body.note !== 'string' || body.note.length > 4000)) throw new AppError('FA281');
  return { answers, note: body.note ?? null };
}

/**
 * Tarefas de quem executa (retaguarda e app): as dos perfis da pessoa nas filiais dela. Quem pode
 * ver, iniciar e preencher fica no banco.
 */
@Controller('tasks')
@UseGuards(SessionGuard)
export class TasksController {
  constructor(@Inject(TasksService) private readonly tasks: TasksService) {}

  /** As pendentes dos meus perfis, as que iniciei e as que finalizei nos últimos dias. */
  @Get('mine')
  @Throttle(POLL)
  mine() {
    return this.tasks.run('SELECT app.my_tasks() AS x');
  }

  /**
   * Ranking do mês para toda a equipe: month (aaaa-mm, padrão o atual) e branch. O banco decide as
   * filiais e se a pessoa recebe os atrasos e as notas (só quem acompanha as tarefas).
   */
  @Get('ranking')
  @Throttle(POLL)
  ranking(@Query('month') month?: string, @Query('branch') branch?: string) {
    if (month !== undefined && month !== '' && !/^\d{4}-\d{2}$/.test(month)) throw new AppError('FA005');
    const filters = { month: month || undefined, branch: branch ? requireUuid(branch) : undefined };
    return this.tasks.run('SELECT app.task_ranking($1::jsonb) AS x', [JSON.stringify(filters)]);
  }

  @Post(':id/start')
  @HttpCode(200)
  @Throttle(WRITE)
  start(@Param('id') id: string) {
    return this.tasks.run('SELECT app.start_task($1) AS x', [requireUuid(id)]);
  }

  /** Guarda o preenchimento sem finalizar. */
  @Post(':id/save')
  @HttpCode(200)
  @Throttle(WRITE)
  save(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.tasks.run('SELECT app.save_task($1, $2::jsonb) AS x', [requireUuid(id), JSON.stringify(progressOf(rawBody))]);
  }

  @Post(':id/finish')
  @HttpCode(200)
  @Throttle(WRITE)
  finish(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.tasks.run('SELECT app.finish_task($1, $2::jsonb) AS x', [requireUuid(id), JSON.stringify(progressOf(rawBody))]);
  }

  /** Foto, vídeo ou áudio: o corpo é o arquivo; o tipo vem no Content-Type e kind diz qual dos três. */
  @Put(':id/files')
  @Throttle(WRITE)
  attach(@Param('id') id: string, @Req() request: Request, @Query('kind') kind?: string) {
    return this.tasks.upload(request, requireUuid(id), kind);
  }

  @Post('files/:id/remove')
  @HttpCode(200)
  @Throttle(WRITE)
  async detach(@Param('id') id: string) {
    await this.tasks.run('SELECT app.remove_task_file($1) AS x', [requireUuid(id)]);
    return { status: 'ok' };
  }

  @Get('files/:id')
  file(@Param('id') id: string, @Res() response: Response) {
    return this.tasks.download(requireUuid(id), response);
  }
}

/** Acompanhamento das tarefas pelo gerente: quadro do período e cancelamento. */
@Controller('admin/tasks')
@UseGuards(SessionGuard)
export class TaskBoardController {
  constructor(@Inject(TasksService) private readonly tasks: TasksService) {}

  /** from e to (aaaa-mm-dd, padrão hoje), branch e status (all, open, late, done, cancelled). */
  @Get()
  board(@Query('from') from?: string, @Query('to') to?: string, @Query('branch') branch?: string, @Query('status') status?: string) {
    for (const value of [from, to]) if (value !== undefined && value !== '' && !DAY.test(value)) throw new AppError('FA005');
    if (status !== undefined && status !== '' && !STATUSES.has(status)) throw new AppError('FA005');
    const filters = { from: from || undefined, to: to || undefined, branch: branch ? requireUuid(branch) : undefined, status: status || undefined };
    return this.tasks.run('SELECT app.tasks($1::jsonb) AS x', [JSON.stringify(filters)]);
  }

  @Post(':id/cancel')
  @HttpCode(200)
  @Throttle(WRITE)
  async cancel(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const reason = asBody(rawBody).reason;
    if (typeof reason !== 'string' || reason.length > 500) throw new AppError('FA302');
    await this.tasks.run('SELECT app.cancel_task($1, $2) AS x', [requireUuid(id), reason]);
    return { status: 'ok' };
  }
  /** Avalia a tarefa finalizada: de 1 a 5 estrelas, com comentário opcional. Pode corrigir depois. */
  @Post(':id/rate')
  @HttpCode(200)
  @Throttle(WRITE)
  rate(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const comment = body.comment ?? null;
    if (!Number.isInteger(body.rating) || (comment !== null && (typeof comment !== 'string' || comment.length > 2000))) throw new AppError('FA290');
    return this.tasks.run('SELECT app.rate_task($1, $2, $3) AS x', [requireUuid(id), body.rating, comment]);
  }

}

/** Rotinas de tarefas: lista (com os perfis e as filiais do formulário), cria e altera. Regras no banco. */
@Controller('admin/task-routines')
@UseGuards(SessionGuard)
export class TaskRoutinesController {
  constructor(@Inject(TasksService) private readonly tasks: TasksService) {}

  @Get()
  list() {
    return this.tasks.run('SELECT app.task_routines() AS x');
  }

  private async save(id: string | null, rawBody: unknown) {
    const body = asBody(rawBody);
    // O formato fino (horários, datas, limites) o banco confere; aqui só o que estouraria o envio.
    for (const field of ['roles', 'branches', 'items', 'weekdays']) {
      const value = body[field];
      if (value !== undefined && value !== null && (!Array.isArray(value) || value.length > 500)) throw new AppError('FA277');
    }
    if (JSON.stringify(body).length > 100_000) throw new AppError('FA277');
    return { id: await this.tasks.run<string>('SELECT app.save_task_routine($1, $2::jsonb) AS x', [id, JSON.stringify(body)]) };
  }

  @Post()
  @Throttle(WRITE)
  create(@RequestBody() rawBody: unknown) {
    return this.save(null, rawBody);
  }

  @Post(':id')
  @HttpCode(200)
  @Throttle(WRITE)
  update(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.save(requireUuid(id), rawBody);
  }
}
