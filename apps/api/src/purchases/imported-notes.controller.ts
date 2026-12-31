import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, Res, UseGuards } from '@nestjs/common';
import type { Response } from 'express';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, optionalText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const KINDS = new Set(['purchase', 'customer_return', 'other_entry', 'own_entry', 'supplier_return', 'transfer', 'other_output']);

function optionalDay(value?: string): string | null {
  if (value === undefined || value === '') return null;
  if (!DAY.test(value) || Number.isNaN(Date.parse(`${value}T00:00:00Z`))) throw new AppError('FA005');
  return value;
}

/** Vínculos escolhidos na prévia, com o fracionamento que estava na tela. */
function fractionTargets(body: Record<string, unknown>) {
  const targets = body.targets;
  if (!Array.isArray(targets) || targets.length === 0 || targets.length > 200) throw new AppError('FA005');
  return targets.map((raw) => {
    const target = asBody(raw);
    if (typeof target.fraction !== 'number' || !Number.isFinite(target.fraction)) throw new AppError('FA005');
    return { linkId: requireUuid(target.linkId), branchId: requireUuid(target.branchId), fraction: target.fraction };
  });
}

/** NF-e de estoque trazidas pela importação (compras, transferências, devoluções). O banco decide quem vê. */
@Controller('admin/imported-notes')
@UseGuards(SessionGuard)
export class ImportedNotesController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list(
    @Query('branch') branch?: string,
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('kind') kind?: string,
  ) {
    if (kind !== undefined && kind !== '' && !KINDS.has(kind)) throw new AppError('FA005');
    const params = [branch ? requireUuid(branch) : null, optionalDay(from), optionalDay(to), kind || null];
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.list_imported_notes($1, $2, $3, $4)', params)).rows,
    );
  }

  /** Notas cuja quantidade não é a do fracionamento do fornecedor de hoje (o banco escolhe as filiais). */
  @Get('fractions')
  fractions() {
    return this.database.withContext(
      async (client) => (await client.query<{ p: unknown }>('SELECT app.imported_fraction_preview() AS p')).rows[0].p,
    );
  }

  /** Auditoria do produto: as notas importadas dele que foram refeitas. */
  @Get('fractions/history')
  fractionHistory(@Query('product') product?: string) {
    const productId = requireUuid(product);
    return this.database.withContext(
      async (client) => (await client.query<{ h: unknown }>('SELECT app.product_imported_fraction_history($1) AS h', [productId])).rows[0].h,
    );
  }

  /** Refaz essas notas com o fracionamento de hoje: item, estoque e custo (tudo ou nada, no banco). */
  @Post('fractions')
  @HttpCode(200)
  reprocessFractions(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const params = [JSON.stringify(fractionTargets(body)), optionalText(body, 'reason', 500)];
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.reprocess_imported_fractions($1::jsonb, $2) AS r', params)).rows[0].r,
    );
  }

  @Get(':id')
  detail(@Param('id') id: string) {
    const noteId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ d: unknown }>('SELECT app.imported_note_detail($1) AS d', [noteId]);
      if (rows[0].d === null) throw new AppError('FA006');
      return rows[0].d;
    });
  }

  /** XML da NF-e como veio no arquivo importado. */
  @Get(':id/xml')
  async xml(@Param('id') id: string, @Res() response: Response) {
    const noteId = requireUuid(id);
    const file = await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ x: { access_key: string; xml: string } | null }>('SELECT app.imported_note_xml($1) AS x', [noteId]);
      if (rows[0].x === null) throw new AppError('FA006');
      return rows[0].x;
    });
    response.status(200).type('application/xml; charset=utf-8').attachment(`NFe-${file.access_key}.xml`).send(file.xml);
  }
}
