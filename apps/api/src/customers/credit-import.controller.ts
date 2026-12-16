import { Body as RequestBody, Controller, HttpCode, Inject, Post, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { CreditImportFormatError, MAX_ROWS, readCreditImportCsv } from './credit-import-csv.js';

/** Tipo do corpo desta rota: JSON grande (o arquivo inteiro), com limite próprio (ver AppModule). */
export const CREDIT_IMPORT_CONTENT_TYPE = 'application/vnd.suri.credit-import+json';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * Importação do crediário de outro sistema. Corpo: {csv, choices}; choices liga o código do
 * cliente no sistema anterior a um cliente daqui ({customerId}) ou a um CPF/CNPJ ({document}).
 * A prévia faz tudo e desfaz; as regras ficam em app.import_credit.
 */
@Controller('admin/credit-import')
@UseGuards(SessionGuard)
export class CreditImportController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post('preview')
  @HttpCode(200)
  preview(@RequestBody() rawBody: unknown) {
    return this.run(rawBody, false);
  }

  @Post()
  @HttpCode(200)
  apply(@RequestBody() rawBody: unknown) {
    return this.run(rawBody, true);
  }

  private async run(rawBody: unknown, apply: boolean) {
    if (typeof rawBody !== 'object' || rawBody === null || Array.isArray(rawBody)) throw new AppError('FA005');
    const { csv, choices } = rawBody as { csv?: unknown; choices?: unknown };
    if (typeof csv !== 'string' || csv.trim() === '') throw new AppError('FA005');
    let rows;
    try {
      rows = readCreditImportCsv(csv);
    } catch (error) {
      if (error instanceof CreditImportFormatError) {
        throw new AppError('FA341', { detail: `Linha ${error.line}, coluna ${error.column}.` });
      }
      throw error;
    }
    if (rows.length === 0 || rows.length > MAX_ROWS) throw new AppError('FA341', { detail: 'Arquivo sem linhas ou com mais de 20.000.' });

    const picked: Record<string, { customer_id: string } | { document: string }> = {};
    if (choices !== undefined && choices !== null) {
      if (typeof choices !== 'object' || Array.isArray(choices)) throw new AppError('FA005');
      const entries = Object.entries(choices as Record<string, unknown>);
      if (entries.length > 5_000) throw new AppError('FA005');
      for (const [code, choice] of entries) {
        const value = (choice ?? {}) as { customerId?: unknown; document?: unknown };
        if (code.length > 60) throw new AppError('FA005');
        if (typeof value.customerId === 'string' && UUID.test(value.customerId)) {
          picked[code] = { customer_id: value.customerId };
        } else if (typeof value.document === 'string' && /^[\d./-]{1,20}$/.test(value.document.trim())) {
          picked[code] = { document: value.document.trim() };
        } else {
          throw new AppError('FA005');
        }
      }
    }

    return this.database.withContext(async (client) => {
      const { rows: found } = await client.query<{ r: unknown }>('SELECT app.import_credit($1::jsonb, $2::jsonb, $3) AS r', [
        JSON.stringify(rows), JSON.stringify(picked), apply,
      ]);
      return found[0].r;
    });
  }
}
