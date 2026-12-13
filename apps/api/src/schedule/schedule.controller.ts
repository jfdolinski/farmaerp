import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Put, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const WRITE = { default: { limit: 300, ttl: 60_000 } };

/**
 * Cadastros da escala da equipe, por filial: regras (horário da loja, piso por perfil, sobre-escala,
 * domingos de folga), turnos por perfil e os dados de cada pessoa (carga semanal e turno preferido).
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
}
