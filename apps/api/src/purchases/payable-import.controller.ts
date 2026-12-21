import { Body as RequestBody, Controller, HttpCode, Inject, Post, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { MAX_ROWS, PayableImportFormatError, readPayableImportCsv } from './payable-import-csv.js';

/** Tipo do corpo desta rota: JSON com o arquivo inteiro, com limite próprio (ver AppModule). */
export const PAYABLE_IMPORT_CONTENT_TYPE = 'application/vnd.suri.payable-import+json';

/**
 * Importação de contas a pagar em aberto de outro sistema. Corpo: {branch, csv}. A prévia só confere;
 * a importação grava as linhas novas e pula as já importadas e as recusadas. Regras em app.import_payables.
 */
@Controller('admin/payable-import')
@UseGuards(SessionGuard)
export class PayableImportController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post('preview')
  @HttpCode(200)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  preview(@RequestBody() rawBody: unknown) {
    return this.run(rawBody, false);
  }

  @Post()
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  apply(@RequestBody() rawBody: unknown) {
    return this.run(rawBody, true);
  }

  private async run(rawBody: unknown, apply: boolean) {
    if (typeof rawBody !== 'object' || rawBody === null || Array.isArray(rawBody)) throw new AppError('FA005');
    const { branch, csv } = rawBody as { branch?: unknown; csv?: unknown };
    const branchId = requireUuid(branch);
    if (typeof csv !== 'string' || csv.trim() === '') throw new AppError('FA389', { detail: 'Arquivo vazio.' });
    let rows;
    try {
      rows = readPayableImportCsv(csv);
    } catch (error) {
      if (error instanceof PayableImportFormatError) throw new AppError('FA389', { detail: `Falta a coluna ${error.column}.` });
      throw error;
    }
    if (rows.length === 0 || rows.length > MAX_ROWS) throw new AppError('FA389', { detail: 'Arquivo sem linhas ou com mais de 5.000.' });
    return this.database.withContext(async (client) => {
      const { rows: found } = await client.query<{ r: unknown }>('SELECT app.import_payables($1, $2::jsonb, $3) AS r', [
        branchId, JSON.stringify(rows), apply,
      ]);
      return found[0].r;
    });
  }
}
