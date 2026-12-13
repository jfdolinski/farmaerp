import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Put, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

// A grade grava um lançamento por clique: o limite de escrita é folgado.
const WRITE = { default: { limit: 600, ttl: 60_000 } };

/** Data AAAA-MM-DD que existe no calendário; a regra de quais datas valem fica no banco. */
function requireDate(value: unknown, code: string): string {
  const text = typeof value === 'string' ? value : '';
  const date = /^\d{4}-\d{2}-\d{2}$/.test(text) ? new Date(`${text}T00:00:00Z`) : null;
  if (!date || Number.isNaN(date.getTime()) || date.toISOString().slice(0, 10) !== text) throw new AppError(code);
  return text;
}

/**
 * Cadastros da escala da equipe, por filial: regras (horário da loja, piso por perfil, sobre-escala,
 * domingos de folga), turnos por perfil e os dados de cada pessoa (carga semanal e turno preferido).
 * A grade guarda o que cada pessoa faz em cada dia e devolve os avisos das conferências.
 * As regras e a permissão (schedule.manage na filial) ficam no banco.
 */
@Controller('admin/schedule')
@UseGuards(SessionGuard)
export class ScheduleController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private async run<T = unknown>(sql: string, params: unknown[]): Promise<T> {
    return this.database.withContext(async (client) => (await client.query<{ x: T }>(sql, params)).rows[0].x);
  }

  /** O envio inteiro vai ao banco como JSON; aqui só o que estouraria o tamanho. */
  private json(rawBody: unknown, code: string): string {
    const text = JSON.stringify(asBody(rawBody));
    if (text.length > 50_000) throw new AppError(code);
    return text;
  }

  @Get('config')
  config(@Query('branch') branch?: string) {
    // Sem filial, o banco abre a primeira em que a pessoa monta a escala.
    return this.run('SELECT app.schedule_config($1) AS x', [branch ? requireUuid(branch) : null]);
  }

  @Put('setting')
  @Throttle(WRITE)
  async saveSetting(@Query('branch') branch: string | undefined, @RequestBody() rawBody: unknown) {
    await this.run('SELECT app.save_schedule_setting($1, $2::jsonb) AS x', [requireUuid(branch), this.json(rawBody, 'FA312')]);
    return { status: 'ok' };
  }

  @Post('shifts')
  @Throttle(WRITE)
  async createShift(@Query('branch') branch: string | undefined, @RequestBody() rawBody: unknown) {
    return { id: await this.run<string>('SELECT app.save_schedule_shift(NULL, $1, $2::jsonb) AS x', [requireUuid(branch), this.json(rawBody, 'FA313')]) };
  }

  @Post('shifts/:id')
  @HttpCode(200)
  @Throttle(WRITE)
  async updateShift(@Param('id') id: string, @Query('branch') branch: string | undefined, @RequestBody() rawBody: unknown) {
    return {
      id: await this.run<string>('SELECT app.save_schedule_shift($1, $2, $3::jsonb) AS x', [requireUuid(id), requireUuid(branch), this.json(rawBody, 'FA313')]),
    };
  }

  @Put('people/:userId')
  @Throttle(WRITE)
  async setPerson(@Param('userId') userId: string, @Query('branch') branch: string | undefined, @RequestBody() rawBody: unknown) {
    await this.run('SELECT app.set_schedule_person($1, $2, $3::jsonb) AS x', [requireUuid(branch), requireUuid(userId), this.json(rawBody, 'FA314')]);
    return { status: 'ok' };
  }

  /** A grade de `days` dias a partir de `from`, com os avisos. */
  @Get('grid')
  grid(@Query('branch') branch: string | undefined, @Query('from') from: string | undefined, @Query('days') days: string | undefined) {
    const count = /^\d{1,2}$/.test(days ?? '') ? Number(days) : 7;
    return this.run('SELECT app.schedule_grid($1, $2, $3) AS x', [branch ? requireUuid(branch) : null, requireDate(from, 'FA317'), count]);
  }

  @Put('entries/:userId/:date')
  @Throttle(WRITE)
  async setEntry(@Param('userId') userId: string, @Param('date') date: string, @Query('branch') branch: string | undefined, @RequestBody() rawBody: unknown) {
    await this.run('SELECT app.set_schedule_entry($1, $2, $3, $4::jsonb) AS x', [
      requireUuid(branch), requireUuid(userId), requireDate(date, 'FA315'), this.json(rawBody, 'FA315'),
    ]);
    return { status: 'ok' };
  }

  @Put('days/:date')
  @Throttle(WRITE)
  async setDay(@Param('date') date: string, @Query('branch') branch: string | undefined, @RequestBody() rawBody: unknown) {
    await this.run('SELECT app.set_schedule_day($1, $2, $3::jsonb) AS x', [requireUuid(branch), requireDate(date, 'FA316'), this.json(rawBody, 'FA316')]);
    return { status: 'ok' };
  }

  /** Publica o período: o que está na grade passa a ser o que a equipe vê no Suri Equipe. */
  @Post('publish')
  @HttpCode(200)
  @Throttle(WRITE)
  publish(@Query('branch') branch: string | undefined, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.run('SELECT app.publish_schedule($1, $2, $3) AS x', [requireUuid(branch), requireDate(body.from, 'FA318'), requireDate(body.to, 'FA318')]);
  }

  /** Copia a semana de `source` (segunda) para `weeks` semanas a partir de `target` (segunda). */
  @Post('copy-week')
  @HttpCode(200)
  @Throttle(WRITE)
  async copyWeek(@Query('branch') branch: string | undefined, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const weeks = typeof body.weeks === 'number' && Number.isInteger(body.weeks) ? body.weeks : 1;
    return {
      copied: await this.run<number>('SELECT app.copy_schedule_week($1, $2, $3, $4) AS x', [
        requireUuid(branch), requireDate(body.source, 'FA317'), requireDate(body.target, 'FA317'), weeks,
      ]),
    };
  }
}

/** A escala publicada de quem está logado, para o Suri Equipe. Não pede permissão: cada pessoa vê a sua. */
@Controller('schedule')
@UseGuards(SessionGuard)
export class MyScheduleController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get('mine')
  mine(@Query('from') from: string | undefined, @Query('days') days: string | undefined) {
    const count = /^\d{1,2}$/.test(days ?? '') ? Number(days) : 28;
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.my_schedule($1, $2) AS x', [from ? requireDate(from, 'FA317') : null, count])).rows[0].x);
  }
}
