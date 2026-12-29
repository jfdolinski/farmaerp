import { Body as RequestBody, Controller, HttpCode, Inject, Post, UseGuards } from '@nestjs/common';
import { asBody, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from './terminal.guard.js';

/**
 * Cupom de desconto no caixa, só com internet: reserva (a venda confirma), liberação quando a venda não
 * acontece e a pergunta, ao concluir, se o cliente ganhou um cupom. As regras ficam no banco.
 */
@Controller('terminals/coupons')
@UseGuards(TerminalGuard)
export class TerminalCouponController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post('reserve')
  @HttpCode(200)
  reserve(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const code = requireText(body, 'code', 20);
    const customerId = body.customerId === undefined || body.customerId === null ? null : requireUuid(body.customerId);
    return this.database.withContext(async (client) =>
      (await client.query<{ result: unknown }>('SELECT app.pdv_coupon_reserve($1, $2) AS result', [code, customerId])).rows[0].result,
    );
  }

  @Post('release')
  @HttpCode(200)
  async release(@RequestBody() rawBody: unknown) {
    const reservationId = requireUuid(asBody(rawBody).reservationId);
    await this.database.withContext((client) => client.query('SELECT app.pdv_coupon_release($1)', [reservationId]));
    return { status: 'released' };
  }

  @Post('award')
  @HttpCode(200)
  award(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (!Array.isArray(body.items) || body.items.length === 0 || body.items.length > 999) throw new AppError('FA005');
    const data = {
      sale_id: requireUuid(body.saleId),
      customer_id: requireUuid(body.customerId),
      items: body.items.map((raw) => {
        const item = asBody(raw);
        const total = item.total;
        if (typeof total !== 'number' || !Number.isFinite(total) || total < 0 || total > 9_999_999 || Number(total.toFixed(2)) !== total) {
          throw new AppError('FA005');
        }
        return { product_id: requireUuid(item.productId), total };
      }),
    };
    return this.database.withContext(async (client) => ({
      coupons: (await client.query<{ result: unknown[] }>('SELECT app.pdv_coupon_award($1::jsonb) AS result', [JSON.stringify(data)])).rows[0].result,
    }));
  }
}
