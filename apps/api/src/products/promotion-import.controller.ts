import { codeFromDbError, FALLBACK_CODE, getError } from '@farmaerp/error-catalog';
import { Body as RequestBody, Controller, Get, Header, HttpCode, Inject, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { MAX_PROMOTION_ROWS, PROMOTION_MODEL_CSV, readPromotionImportCsv } from './promotion-import-csv.js';

interface DbError { line: number; barcode: string | null; sqlstate: string; constraint: string | null; detail: string | null }
interface DbResult {
  total: number; created: number; replaced: number; unchanged: number; failed: number;
  errors: DbError[]; warnings: { line: number; barcode: string | null }[];
}

/** Importação de promoções (preço fixo, com início e fim) por planilha. As regras ficam no banco. */
@Controller('admin/discount-rules/import')
@UseGuards(SessionGuard)
export class PromotionImportController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get('model')
  @Header('Content-Type', 'text/csv; charset=utf-8')
  model(): string {
    return `﻿${PROMOTION_MODEL_CSV}`;
  }

  /** Conferência: mostra o que a planilha faria, sem gravar nada. */
  @Post('preview')
  @HttpCode(200)
  preview(@RequestBody() rawBody: unknown, @Query('filial') branch?: string) {
    return this.run(rawBody, branch, false);
  }

  @Post()
  @HttpCode(200)
  apply(@RequestBody() rawBody: unknown, @Query('filial') branch?: string) {
    return this.run(rawBody, branch, true);
  }

  private async run(rawBody: unknown, branch: string | undefined, apply: boolean) {
    // Sem filial: a promoção vale na rede inteira.
    const branchId = branch ? requireUuid(branch) : null;
    if (typeof rawBody !== 'string' || rawBody.trim() === '') throw new AppError('FA005');
    const { rows, header } = readPromotionImportCsv(rawBody);
    if (rows.length === 0 || rows.length > MAX_PROMOTION_ROWS) throw new AppError('FA005');
    const result = await this.database.withContext(async (client) => {
      const { rows: found } = await client.query<{ r: DbResult }>('SELECT app.import_promotions($1, $2::jsonb, $3) AS r', [
        branchId, JSON.stringify(rows), apply,
      ]);
      return found[0].r;
    });
    // O nome do arquivo volta no relatório, para a pessoa reconhecer a linha.
    const names = new Map(rows.map((row) => [row.line, row.name]));
    return {
      applied: apply,
      header,
      total: result.total,
      created: result.created,
      replaced: result.replaced,
      unchanged: result.unchanged,
      failed: result.failed,
      errors: result.errors.map((error) => {
        const entry = getError(codeFromDbError({ code: error.sqlstate, constraint: error.constraint ?? undefined }) ?? FALLBACK_CODE);
        return {
          line: error.line, barcode: error.barcode, name: names.get(error.line) ?? null,
          code: entry.code, message: entry.message, field: error.detail,
        };
      }),
      warnings: result.warnings.map((warning) => ({ ...warning, name: names.get(warning.line) ?? null })),
    };
  }
}
