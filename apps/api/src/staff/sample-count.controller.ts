import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Put, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { verifyPassword } from '../auth/password.js';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

type Result = { result: unknown };

/** Data no formato do calendário (AAAA-MM-DD); o banco confere se existe. */
function optionalDate(value: unknown): string | null {
  if (value === undefined || value === null || value === '') return null;
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value)) throw new AppError('FA005');
  return value;
}

/** Agendamento como a tela manda; a data precisa vir no formato do calendário (o banco confere o resto). */
function scheduleJson(rawBody: unknown): string {
  const body = asBody(rawBody);
  if (optionalDate(body.startOn) === null) throw new AppError('FA005');
  return JSON.stringify(body);
}

/**
 * Contagem por amostra no app do funcionário: a pessoa escolhida recebe a lista do dia (sem o
 * saldo do sistema) e lança o que contou. As regras ficam no banco.
 */
@Controller('staff-app/sample-counts')
@UseGuards(SessionGuard)
export class StaffSampleCountController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private run(sql: string, params: unknown[] = []) {
    return this.database.withContext(async (client) => (await client.query<Result>(sql, params)).rows[0].result);
  }

  /** As contagens abertas de quem está no app, com os produtos e os códigos de barras. */
  @Get()
  mine() {
    return this.run('SELECT app.my_sample_counts() AS result');
  }

  /** Lança (ou corrige) a quantidade contada de um produto. */
  @Post('items/:id')
  @HttpCode(200)
  @Throttle({ default: { limit: 300, ttl: 60_000 } })
  count(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (typeof body.quantity !== 'number' || !Number.isFinite(body.quantity)) throw new AppError('FA577');
    return this.run('SELECT app.set_sample_count_item($1, $2) AS result', [requireUuid(id), body.quantity]);
  }
}

/**
 * Contagem por amostra na retaguarda: agendamentos, contagens com o motivo de cada produto, o que
 * fazer com as diferenças e a acuracidade. O ajuste do estoque pede a senha de quem ajusta.
 */
@Controller('admin/sample-counts')
@UseGuards(SessionGuard)
export class SampleCountController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private run(sql: string, params: unknown[] = []) {
    return this.database.withContext(async (client) => (await client.query<Result>(sql, params)).rows[0].result);
  }

  /** Tudo o que a tela mostra: opções, agendamentos, contagens e acuracidade do período. */
  @Get()
  panel(@Query('branch') branch?: string, @Query('from') from?: string, @Query('to') to?: string) {
    const branchId = branch ? requireUuid(branch) : null;
    return this.run(
      `SELECT jsonb_build_object(
         'counts', app.sample_counts($1), 'schedules', app.sample_count_schedules($1),
         'options', app.sample_count_options(), 'accuracy', app.sample_count_accuracy($2, $3, $1)) AS result`,
      [branchId, optionalDate(from), optionalDate(to)],
    );
  }

  @Post('schedules')
  @HttpCode(200)
  async create(@RequestBody() rawBody: unknown) {
    return { id: await this.run('SELECT app.save_sample_count_schedule(NULL, $1::jsonb) AS result', [scheduleJson(rawBody)]) };
  }

  @Put('schedules/:id')
  async update(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    await this.run('SELECT app.save_sample_count_schedule($1, $2::jsonb) AS result', [requireUuid(id), scheduleJson(rawBody)]);
    return { status: 'ok' };
  }

  @Post('schedules/:id/active')
  @HttpCode(200)
  async setActive(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (typeof body.active !== 'boolean') throw new AppError('FA005');
    await this.run('SELECT app.set_sample_count_schedule_active($1, $2) AS result', [requireUuid(id), body.active]);
    return { status: 'ok' };
  }

  /** Gera agora a contagem de hoje do agendamento. */
  @Post('schedules/:id/generate')
  @HttpCode(200)
  async generate(@Param('id') id: string) {
    return { id: await this.run('SELECT app.generate_sample_count($1) AS result', [requireUuid(id)]) };
  }

  @Get(':id')
  detail(@Param('id') id: string) {
    return this.run('SELECT app.sample_count_detail($1) AS result', [requireUuid(id)]);
  }

  /** Ajusta o estoque ao contado (com a senha de quem ajusta) ou mantém o saldo dos itens escolhidos. */
  @Post(':id/resolve')
  @HttpCode(200)
  @Throttle({ default: { limit: 20, ttl: 60_000 } })
  async resolve(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const countId = requireUuid(id);
    if (body.action !== 'adjust' && body.action !== 'keep') throw new AppError('FA005');
    if (!Array.isArray(body.itemIds) || body.itemIds.length === 0 || body.itemIds.length > 500) throw new AppError('FA005');
    const itemIds = body.itemIds.map(requireUuid);
    const password = body.action === 'adjust' ? requireText(body, 'password', 200) : null;
    const resolved = await this.database.withContext(async (client) => {
      if (password !== null) {
        const { rows } = await client.query<{ hash: string | null }>('SELECT app.current_password_hash() AS hash');
        if (!rows[0].hash || !(await verifyPassword(rows[0].hash, password))) throw new AppError('FA409');
      }
      return (await client.query<Result>('SELECT app.resolve_sample_count_items($1, $2::uuid[], $3) AS result', [countId, itemIds, body.action]))
        .rows[0].result;
    });
    return { resolved };
  }

  @Post(':id/close')
  @HttpCode(200)
  async close(@Param('id') id: string) {
    await this.run('SELECT app.close_sample_count($1) AS result', [requireUuid(id)]);
    return { status: 'ok' };
  }
}
