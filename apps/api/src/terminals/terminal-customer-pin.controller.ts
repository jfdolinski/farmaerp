import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { hashPin, isAcceptablePin, pinMatches } from '../auth/pin.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from './terminal.guard.js';

/**
 * PIN do cliente e os saldos da tela do cliente, só com internet. O PIN aberto só existe aqui, no
 * corpo da chamada: não vai para o banco, para a URL nem para o log. O banco conta os erros e bloqueia.
 */
@Controller('terminals/customers')
@UseGuards(TerminalGuard)
export class TerminalCustomerPinController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get(':id/pin')
  status(@Param('id') id: string) {
    const customerId = requireUuid(id);
    return this.database.withContext(async (client) =>
      (await client.query<{ r: unknown }>('SELECT app.pdv_customer_pin_status($1) AS r', [customerId])).rows[0].r,
    );
  }

  @Post(':id/pin')
  @HttpCode(200)
  @Throttle({ default: { limit: 20, ttl: 60_000 } })
  async save(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const customerId = requireUuid(id);
    const body = asBody(rawBody);
    const operatorId = requireUuid(body.operatorId);
    if (!isAcceptablePin(body.pin)) throw new AppError('FA965');
    const hash = await hashPin(body.pin);
    await this.database.withContext((client) =>
      client.query('SELECT app.pdv_set_customer_pin($1, $2, $3)', [operatorId, customerId, hash]),
    );
    return { status: 'ok' };
  }

  @Post(':id/balances')
  @HttpCode(200)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async balances(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const customerId = requireUuid(id);
    const pin = asBody(rawBody).pin;
    if (typeof pin !== 'string' || !/^\d{4,6}$/.test(pin)) throw new AppError('FA517');
    const attempt = await this.database.withContext(async (client) =>
      (
        await client.query<{ r: { status: 'none' | 'locked' | 'check'; hash?: string; lastTry?: boolean } }>(
          'SELECT app.pdv_customer_pin_attempt($1) AS r',
          [customerId],
        )
      ).rows[0].r,
    );
    if (attempt.status === 'none') throw new AppError('FA519');
    if (attempt.status === 'locked') throw new AppError('FA518');
    if (!(await pinMatches(pin, attempt.hash!))) {
      if (!attempt.lastTry) throw new AppError('FA517');
      await this.database.withContext((client) => client.query('SELECT app.pdv_customer_pin_locked($1)', [customerId]));
      throw new AppError('FA518');
    }
    return this.database.withContext(async (client) =>
      (await client.query<{ r: unknown }>('SELECT app.pdv_customer_balances($1, $2) AS r', [customerId, attempt.hash])).rows[0].r,
    );
  }
}
