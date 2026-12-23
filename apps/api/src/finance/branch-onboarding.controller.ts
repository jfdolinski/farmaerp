import { Body as RequestBody, Controller, Get, Inject, Put, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

/** Implantação de filiais: a situação das despesas obrigatórias e as dispensas. Regras no banco. */
@Controller('admin/branch-onboarding')
@UseGuards(SessionGuard)
export class BranchOnboardingController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  /** Usada na tela e no aviso da entrada. */
  @Get()
  status() {
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.branch_onboarding() AS x')).rows[0].x,
    );
  }

  /** Dispensa uma despesa obrigatória na filial (reason) ou desfaz a dispensa (reason null). */
  @Put('expense-exemptions')
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  exempt(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const { reason } = body;
    if (reason !== null && (typeof reason !== 'string' || reason.length > 200)) throw new AppError('FA302');
    const branch = requireUuid(body.branch);
    const type = requireUuid(body.type);
    return this.database.withContext(async (client) => {
      await client.query('SELECT app.set_expense_exemption($1, $2, $3)', [branch, type, reason]);
      return { status: 'ok' };
    });
  }
}
