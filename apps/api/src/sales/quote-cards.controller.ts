import {
  Body as RequestBody,
  Controller,
  Get,
  Inject,
  Param,
  Post,
  Put,
  Query,
  UseGuards,
} from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

/** Número inteiro da plaquinha; a faixa e os limites são conferidos no banco (FA298). */
function cardNumber(value: unknown): number {
  if (typeof value !== 'number' || !Number.isInteger(value)) throw new AppError('FA298');
  return value;
}

/** Nome opcional da plaquinha (ex.: a cor); o banco limpa e confere o tamanho. */
function cardLabel(value: unknown): string | null {
  if (value === undefined || value === null || value === '') return null;
  if (typeof value !== 'string' || value.length > 100) throw new AppError('FA298');
  return value;
}

/** Plaquinhas do orçamento por filial: lista, cadastro por faixa e alteração. */
@Controller('admin/quote-cards')
@UseGuards(SessionGuard)
export class QuoteCardsController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get()
  list(@Query('filial') branch?: string) {
    const branchId = requireUuid(branch);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: unknown }>('SELECT app.quote_cards($1) AS r', [branchId]);
      return rows[0].r;
    });
  }

  @Post()
  create(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const branchId = requireUuid(body.branch_id);
    const from = cardNumber(body.from);
    const to = body.to === undefined || body.to === null ? from : cardNumber(body.to);
    const label = cardLabel(body.label);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ n: number }>('SELECT app.create_quote_cards($1, $2, $3, $4) AS n', [
        branchId, from, to, label,
      ]);
      return { created: rows[0].n };
    });
  }

  @Put(':id')
  update(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const cardId = requireUuid(id);
    const body = asBody(rawBody);
    const label = cardLabel(body.label);
    if (body.active !== undefined && typeof body.active !== 'boolean') throw new AppError('FA298');
    if (body.delete !== undefined && typeof body.delete !== 'boolean') throw new AppError('FA298');
    return this.database.withContext(async (client) => {
      await client.query('SELECT app.update_quote_card($1, $2, $3, $4)', [
        cardId, label, body.active ?? null, body.delete === true,
      ]);
      return { id: cardId };
    });
  }
}
