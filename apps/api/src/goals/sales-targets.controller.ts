import { Body as RequestBody, Controller, Delete, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, optionalText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const MONTH = /^\d{4}-(0[1-9]|1[0-2])$/;
const optionalUuid = (value?: string) => (value ? requireUuid(value) : undefined);

/**
 * Metas por quantidade, produto e fabricante, por filial e vendedor, no mês. As regras, o atingido
 * (calculado na hora pelas vendas) e quem vê o quê ficam no banco.
 */
@Controller('admin/sales-targets')
@UseGuards(SessionGuard)
export class SalesTargetsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  /** Metas do mês (aaaa-mm) com o atingido. */
  @Get()
  list(@Query('month') month?: string, @Query('branch') branch?: string, @Query('seller') seller?: string) {
    if (!month || !MONTH.test(month)) throw new AppError('FA005');
    const filters = { branch: optionalUuid(branch), seller: optionalUuid(seller) };
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.sales_targets($1::date, $2::jsonb) AS x', [`${month}-01`, JSON.stringify(filters)])).rows[0].x,
    );
  }

  /** Fabricantes da rede, para escolher o alvo da meta. */
  @Get('manufacturers')
  manufacturers(@Query('q') query?: string) {
    const text = (query ?? '').trim().slice(0, 60);
    return this.database.withContext(async (client) =>
      (await client.query<{ name: string }>('SELECT name FROM app.list_manufacturers($1)', [text])).rows.map((row) => row.name),
    );
  }

  /** Lança a meta ou muda o valor da que já existe com a mesma filial, mês, vendedor, tipo e alvo. */
  @Post()
  @HttpCode(200)
  async set(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const branchId = requireUuid(body.branchId);
    if (typeof body.month !== 'string' || !MONTH.test(body.month)) throw new AppError('FA533');
    const sellerId = body.sellerId === undefined || body.sellerId === null || body.sellerId === '' ? null : requireUuid(body.sellerId);
    if (typeof body.kind !== 'string') throw new AppError('FA533');
    const product = optionalText(body, 'product', 60);
    const manufacturer = optionalText(body, 'manufacturer', 120);
    const measure = optionalText(body, 'measure', 20);
    const amount = typeof body.amount === 'number' ? body.amount
      : typeof body.amount === 'string' && /^\d{1,9}(\.\d{1,3})?$/.test(body.amount) ? Number(body.amount) : Number.NaN;
    if (!Number.isFinite(amount)) throw new AppError('FA533');
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>(
        'SELECT app.set_sales_target($1, $2::date, $3, $4, $5, $6, $7, $8) AS id',
        [branchId, `${body.month as string}-01`, sellerId, body.kind, product || null, manufacturer || null, measure || null, amount],
      );
      return { id: rows[0].id };
    });
  }

  @Delete(':id')
  @HttpCode(200)
  async remove(@Param('id') id: string) {
    const targetId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.remove_sales_target($1)', [targetId]));
    return { ok: true };
  }
}
