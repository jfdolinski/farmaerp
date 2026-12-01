import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from './terminal.guard.js';

const STATUSES = new Set(['pending', 'separating', 'awaiting_customer', 'ready', 'rejected']);

/** Andamentos da lista, separados por vírgula; vazio ou ausente é "todos". */
export function separationStatuses(value: unknown): string[] | null {
  if (value === undefined || value === '') return null;
  if (typeof value !== 'string' || value.length > 100) throw new AppError('FA005');
  const list = value.split(',');
  if (list.some((status) => !STATUSES.has(status))) throw new AppError('FA005');
  return list;
}

/**
 * Separação dos pedidos de canais no PDV (só com internet): a lista e o detalhe da filial do
 * terminal, pegar, devolver ou tomar o pedido, concluir (itens, conferência e liberação) e cancelar.
 * Quem está no terminal vai em userId; o banco confere a permissão de separar.
 */
@Controller('terminals/separation')
@UseGuards(TerminalGuard)
export class TerminalSeparationController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private run(sql: string, params: unknown[]) {
    return this.database.withContext(async (client) => (await client.query<{ r: unknown }>(sql, params)).rows[0].r ?? null);
  }

  @Get()
  list(@Query('userId') userId: unknown, @Query('statuses') statuses: unknown) {
    return this.run('SELECT app.pdv_separation_list($1, $2) AS r', [requireUuid(userId), separationStatuses(statuses)]);
  }

  @Get(':id')
  detail(@Param('id') id: string, @Query('userId') userId: unknown) {
    return this.run('SELECT app.pdv_separation_detail($1, $2) AS r', [requireUuid(userId), requireUuid(id)]);
  }

  @Post(':id/claim')
  @HttpCode(200)
  claim(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (body.takeOver !== undefined && typeof body.takeOver !== 'boolean') throw new AppError('FA005');
    return this.run('SELECT app.pdv_separation_claim($1, $2, $3) AS r', [requireUuid(body.userId), requireUuid(id), body.takeOver === true]);
  }

  @Post(':id/unclaim')
  @HttpCode(200)
  async unclaim(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    await this.run('SELECT app.pdv_separation_unclaim($1, $2) AS r', [requireUuid(asBody(rawBody).userId), requireUuid(id)]);
    return { status: 'pending' };
  }

  /** Corpo: userId, items [{product_id, quantity}], complete, releaseUserId (sem conferir tudo) e events. */
  @Post(':id/conclude')
  @HttpCode(200)
  conclude(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const payload = {
      items: body.items,
      complete: body.complete,
      events: body.events ?? [],
      ...(body.releaseUserId === undefined || body.releaseUserId === null ? {} : { release_user_id: requireUuid(body.releaseUserId) }),
    };
    return this.run('SELECT app.pdv_separation_conclude($1, $2, $3::jsonb) AS r', [requireUuid(body.userId), requireUuid(id), JSON.stringify(payload)]);
  }

  @Post(':id/cancel')
  @HttpCode(200)
  async cancel(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (typeof body.reason !== 'string' || body.reason.length > 500) throw new AppError('FA005');
    await this.run('SELECT app.pdv_separation_cancel($1, $2, $3) AS r', [requireUuid(body.userId), requireUuid(id), body.reason]);
    return { status: 'cancelled' };
  }
}
