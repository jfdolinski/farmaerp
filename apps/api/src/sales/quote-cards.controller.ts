import {
  Body as RequestBody,
  Controller,
  Get,
  HttpCode,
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

/** Lista de inteiros da conferência; quantidade e limites são conferidos no banco (FA411). */
function cardNumbers(value: unknown): number[] {
  if (!Array.isArray(value) || value.length > 9999 || !value.every((n) => Number.isInteger(n) && Math.abs(n as number) < 100_000)) {
    throw new AppError('FA411');
  }
  return value as number[];
}

/** Plaquinhas do orçamento por filial: lista, cadastro por faixa, situação, conferência e histórico. */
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

  /** Prévia da conferência: o que falta, o que apareceu e o que não tem cadastro. */
  @Post('check/preview')
  @HttpCode(200)
  preview(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const branchId = requireUuid(body.branch_id);
    const numbers = cardNumbers(body.numbers);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: unknown }>('SELECT app.preview_quote_card_check($1, $2) AS r', [branchId, numbers]);
      return rows[0].r;
    });
  }

  /** Conferência confirmada; missing são as que a prévia mostrou e viram perdidas (vazio: só confere). */
  @Post('check')
  @HttpCode(200)
  check(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const branchId = requireUuid(body.branch_id);
    const numbers = cardNumbers(body.numbers);
    if (!Array.isArray(body.missing) || body.missing.length > 9999) throw new AppError('FA411');
    const missing = body.missing.map((id: unknown) => requireUuid(id));
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: unknown }>('SELECT app.confirm_quote_card_check($1, $2, $3) AS r', [branchId, numbers, missing]);
      return rows[0].r;
    });
  }

  @Get(':id/history')
  history(@Param('id') id: string) {
    const cardId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: unknown }>('SELECT app.quote_card_history($1) AS r', [cardId]);
      return rows[0].r;
    });
  }

  /** Está na loja (ok), perdida (lost) ou danificada (damaged), com observação. */
  @Put(':id/condition')
  condition(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const cardId = requireUuid(id);
    const body = asBody(rawBody);
    if (typeof body.condition !== 'string') throw new AppError('FA400');
    if (body.note !== undefined && body.note !== null && (typeof body.note !== 'string' || body.note.length > 500)) throw new AppError('FA400');
    return this.database.withContext(async (client) => {
      await client.query('SELECT app.set_quote_card_condition($1, $2, $3)', [cardId, body.condition, body.note ?? null]);
      return { id: cardId };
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
