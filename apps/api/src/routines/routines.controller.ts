import { Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { RoutineLog } from './routine-log.js';

const DATE = /^\d{4}-\d{2}-\d{2}$/;
const CODE = /^[a-z][a-z0-9_]{1,39}$/;
const optional = (value: string | undefined, pattern: RegExp): string | null => {
  if (value === undefined || value === '') return null;
  if (!pattern.test(value)) throw new AppError('FA005');
  return value;
};

/** Plataforma › Rotinas: a situação das rotinas automáticas e as execuções. Só o administrador da plataforma (o banco confere). */
@Controller('platform/routines')
@UseGuards(SessionGuard)
export class RoutinesController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  @Get()
  board(@Query('from') from?: string, @Query('to') to?: string, @Query('routine') routine?: string, @Query('status') status?: string) {
    const params = [optional(from, DATE), optional(to, DATE), optional(routine, CODE), optional(status, /^[a-z]{2,10}$/)];
    return this.database.withContext(
      async (client) => (await client.query('SELECT app.routine_board($1::date, $2::date, $3, $4) AS b', params)).rows[0].b,
    );
  }

  /** "Executar agora" de uma rotina diária: começa em segundo plano e responde na hora; a tela acompanha pela lista. */
  @Post(':code/run')
  @HttpCode(202)
  async run(@Param('code') code: string) {
    await this.database.withContext((client) => client.query('SELECT app.require_platform_admin()'));
    if (!CODE.test(code)) throw new AppError('FA005');
    await this.routines.runNow(code);
    return { started: true };
  }
}
