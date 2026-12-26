import { Body as RequestBody, Controller, Get, HttpCode, Inject, Post, Query, Req, UseGuards } from '@nestjs/common';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { type AuthenticatedRequest, SessionGuard } from './session.guard.js';

const DATE = /^\d{4}-\d{2}-\d{2}$/;
const APPS = ['web', 'pdv', 'staff', 'display', 'print'];

/** Conta uma tela aberta na retaguarda (sem app) ou no Suri Equipe (app staff). Só o código fixo da tela; o banco recusa identificador (FA434). */
@Controller('screen-usage')
@UseGuards(SessionGuard)
export class ScreenUsageController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post()
  @HttpCode(204)
  async record(@RequestBody() rawBody: unknown, @Req() request: AuthenticatedRequest): Promise<void> {
    // Administrador da plataforma dentro de um cliente: não é uso do cliente.
    if (request.sessionUser?.viewing) return;
    const { screen, tab, app } = asBody(rawBody);
    if (app !== undefined && app !== 'web' && app !== 'staff') throw new AppError('FA434');
    if (typeof screen !== 'string' || screen.length > 100) throw new AppError('FA434');
    if (tab !== undefined && tab !== null && (typeof tab !== 'string' || tab.length > 40)) throw new AppError('FA434');
    await this.database.withContext((client) => client.query('SELECT app.record_screen_usage($1, $2, $3)', [app ?? 'web', screen, tab ?? '']));
  }
}

/** Plataforma › Uso do sistema: só números, nunca quem usou. Só o administrador da plataforma (o banco confere). */
@Controller('platform/screen-usage')
@UseGuards(SessionGuard)
export class PlatformUsageController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  board(@Query('from') from?: string, @Query('to') to?: string, @Query('groupId') groupId?: string, @Query('app') app?: string) {
    if (!DATE.test(from ?? '') || !DATE.test(to ?? '') || (app && !APPS.includes(app))) throw new AppError('FA005');
    const params = [from, to, groupId ? requireUuid(groupId) : null, app || null];
    return this.database.withContext(
      async (client) => (await client.query('SELECT app.screen_usage_board($1::date, $2::date, $3, $4) AS b', params)).rows[0].b,
    );
  }
}

/** Plataforma › Consultas lentas: rotas que passaram do limite, por cliente. Só o administrador da plataforma (o banco confere). */
@Controller('platform/slow-requests')
@UseGuards(SessionGuard)
export class PlatformSlowRequestsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  board(@Query('from') from?: string, @Query('to') to?: string, @Query('groupId') groupId?: string) {
    if (!DATE.test(from ?? '') || !DATE.test(to ?? '')) throw new AppError('FA005');
    const params = [from, to, groupId ? requireUuid(groupId) : null];
    return this.database.withContext(
      async (client) => (await client.query('SELECT app.slow_request_board($1::date, $2::date, $3) AS b', params)).rows[0].b,
    );
  }
}
