import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, Body, optionalText, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;

function optionalNumber(body: Body, field: string, decimals: number): number | null {
  const value = body[field];
  if (value === undefined || value === null) return null;
  if (typeof value !== 'number' || !Number.isFinite(value) || Math.abs(value) > 9_999_999 || Number(value.toFixed(decimals)) !== value) {
    throw new AppError('FA005');
  }
  return value;
}

function optionalDay(body: Body, field: string): string | null {
  const value = optionalText(body, field, 10);
  if (value !== null && !DAY.test(value)) throw new AppError('FA005');
  return value;
}

function uuids(body: Body, field: string): string[] {
  const value = body[field] ?? [];
  if (!Array.isArray(value) || value.length > 500) throw new AppError('FA005');
  return value.map((id) => requireUuid(id));
}

/** Cupons de desconto: cadastro, situação e apuração. Regras e permissões no banco. */
@Controller('admin/coupons')
@UseGuards(SessionGuard)
export class CouponsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  /** Cupons com a apuração do período. */
  @Get()
  list(@Query('from') from?: string, @Query('to') to?: string, @Query('branch') branch?: string) {
    if (typeof from !== 'string' || typeof to !== 'string' || !DAY.test(from) || !DAY.test(to)) throw new AppError('FA005');
    const branchId = branch ? requireUuid(branch) : null;
    return this.database.withContext(async (client) =>
      (await client.query<{ result: unknown }>('SELECT app.coupon_campaigns($1, $2, $3) AS result', [from, to, branchId])).rows[0].result,
    );
  }

  @Post()
  create(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const data = {
      name: requireText(body, 'name', 40),
      origin: requireText(body, 'origin', 20),
      discountKind: requireText(body, 'discountKind', 20),
      discountValue: optionalNumber(body, 'discountValue', 2),
      minTotal: optionalNumber(body, 'minTotal', 2),
      validFrom: optionalDay(body, 'validFrom'),
      validTo: optionalDay(body, 'validTo'),
      periodTotal: optionalNumber(body, 'periodTotal', 2),
      periodDays: optionalNumber(body, 'periodDays', 0),
      validityDays: optionalNumber(body, 'validityDays', 0),
      code: optionalText(body, 'code', 40),
      partnerName: optionalText(body, 'partnerName', 100),
      commissionPercent: optionalNumber(body, 'commissionPercent', 4),
      oncePerCustomer: body.oncePerCustomer === true,
      branchIds: uuids(body, 'branchIds'),
      departmentIds: uuids(body, 'departmentIds'),
    };
    if (data.discountValue === null) throw new AppError('FA005');
    return this.database.withContext(async (client) => ({
      id: (await client.query<{ id: string }>('SELECT app.create_coupon_campaign($1::jsonb) AS id', [JSON.stringify(data)])).rows[0].id,
    }));
  }

  /** Pausa, volta ou encerra: pause, resume ou end. */
  @Post(':id/status')
  @HttpCode(200)
  async status(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const campaignId = requireUuid(id);
    const action = requireText(asBody(rawBody), 'action', 10);
    await this.database.withContext((client) => client.query('SELECT app.set_coupon_campaign_status($1, $2)', [campaignId, action]));
    return { status: 'ok' };
  }
}
