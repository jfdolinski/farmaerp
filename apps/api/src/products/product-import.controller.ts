import { codeFromDbError, FALLBACK_CODE, getError } from '@farmaerp/error-catalog';
import { Body as RequestBody, Controller, Get, Header, HttpCode, Inject, Post, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { MAX_ROWS, MODEL_CSV, ProductImportRow, readProductImportCsv } from './product-import-csv.js';

/** Linhas por chamada ao banco: cada bloco é uma transação curta, e o tempo cresce junto com o arquivo. */
const CHUNK = 2_000;
const MAX_ERRORS = 500;

interface DbError { line: number; legacy_code: string | null; sqlstate: string; constraint: string | null; detail: string | null }
interface DbResult { total: number; created: number; updated: number; unchanged: number; failed: number; errors: DbError[] }

/** Importação do cadastro de produtos por planilha. As regras (o que cria, o que atualiza) ficam no banco. */
@Controller('admin/products/import')
@UseGuards(SessionGuard)
export class ProductImportController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get('model')
  @Header('Content-Type', 'text/csv; charset=utf-8')
  model(): string {
    return `﻿${MODEL_CSV}`;
  }

  /** Conferência: mostra o que a planilha faria, sem gravar nada. */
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
    if (typeof rawBody !== 'string' || rawBody.trim() === '') throw new AppError('FA005');
    const { rows, header } = readProductImportCsv(rawBody);
    if (rows.length === 0 || rows.length > MAX_ROWS) throw new AppError('FA005');
    const total = { applied: apply, header, total: 0, created: 0, updated: 0, unchanged: 0, failed: 0 };
    const errors: { line: number; legacyCode: string | null; code: string; message: string; field: string | null }[] = [];
    for (let start = 0; start < rows.length; start += CHUNK) {
      const chunk: ProductImportRow[] = rows.slice(start, start + CHUNK);
      const result = await this.database.withContext(async (client) => {
        const { rows: found } = await client.query<{ r: DbResult }>('SELECT app.import_products($1::jsonb, $2) AS r', [
          JSON.stringify(chunk), apply,
        ]);
        return found[0].r;
      });
      total.total += result.total;
      total.created += result.created;
      total.updated += result.updated;
      total.unchanged += result.unchanged;
      total.failed += result.failed;
      for (const error of result.errors) {
        if (errors.length >= MAX_ERRORS) break;
        const entry = getError(codeFromDbError({ code: error.sqlstate, constraint: error.constraint ?? undefined }) ?? FALLBACK_CODE);
        errors.push({ line: error.line, legacyCode: error.legacy_code, code: entry.code, message: entry.message, field: error.detail });
      }
    }
    return { ...total, errors };
  }
}
