import { Body as RequestBody, Controller, HttpCode, Inject, Post, UseGuards } from '@nestjs/common';
import { asBody, requireMoney, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from './terminal.guard.js';

/**
 * Desconto DVA no caixa, só com internet: o que a janela precisa, a reserva da verba (a venda confirma) e
 * a liberação quando o desconto sai da venda. As regras ficam no banco.
 */
@Controller('terminals/dva')
@UseGuards(TerminalGuard)
export class TerminalDvaController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post('options')
  @HttpCode(200)
  options(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const params = [requireUuid(body.userId), requireUuid(body.saleRef)];
    return this.database.withContext(async (client) =>
      (await client.query<{ result: unknown }>('SELECT app.pdv_dva_options($1, $2) AS result', params)).rows[0].result,
    );
  }

  @Post('reserve')
  @HttpCode(200)
  reserve(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const scope = body.scope;
    if (scope !== 'item' && scope !== 'sale') throw new AppError('FA005');
    const quantity = body.quantity;
    if (
      scope === 'item' &&
      (typeof quantity !== 'number' || !Number.isFinite(quantity) || quantity <= 0 || quantity > 9_999_999 || Number(quantity.toFixed(3)) !== quantity)
    ) {
      throw new AppError('FA005');
    }
    const data = {
      user_id: requireUuid(body.userId),
      sale_ref: requireUuid(body.saleRef),
      competitor_id: requireUuid(body.competitorId),
      scope,
      product_id: scope === 'item' ? requireUuid(body.productId) : null,
      quantity: scope === 'item' ? quantity : null,
      our_total: requireMoney(body.ourTotal),
      competitor_price: requireMoney(body.competitorPrice),
      amount: requireMoney(body.amount),
      replaces: body.replaces === undefined || body.replaces === null ? null : requireUuid(body.replaces),
    };
    if (data.competitor_price === 0 || data.amount === 0) throw new AppError('FA005');
    return this.database.withContext(async (client) =>
      (await client.query<{ result: unknown }>('SELECT app.pdv_dva_reserve($1::jsonb) AS result', [JSON.stringify(data)])).rows[0].result,
    );
  }

  @Post('release')
  @HttpCode(200)
  async release(@RequestBody() rawBody: unknown) {
    const ids = asBody(rawBody).reservationIds;
    if (!Array.isArray(ids) || ids.length === 0 || ids.length > 999) throw new AppError('FA005');
    const reservationIds = ids.map((id) => requireUuid(id));
    await this.database.withContext((client) => client.query('SELECT app.pdv_dva_release($1::uuid[])', [reservationIds]));
    return { status: 'released' };
  }
}
