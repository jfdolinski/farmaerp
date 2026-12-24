import { Body as RequestBody, Controller, Get, HttpCode, Inject, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, Body, optionalText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

/** "Selecionar todos" pode mandar milhares de itens e passa do limite padrão do JSON: tipo próprio, limite maior. */
export const PURCHASE_SUGGESTION_CONTENT_TYPE = 'application/vnd.suri.purchase-suggestion+json';

const BASES = ['minimum', 'maximum', 'sales', 'all'];
const CURVES = ['A', 'B', 'C', 'D', 'none'];
const MAX_PICKED = 10_000;

function optionalDay(body: Body, field: string): string | null {
  const value = optionalText(body, field, 10);
  if (value === null) return null;
  const parsed = new Date(`${value}T00:00:00Z`);
  if (!/^[12]\d{3}-\d{2}-\d{2}$/.test(value) || Number.isNaN(parsed.getTime()) || parsed.toISOString().slice(0, 10) !== value) {
    throw new AppError('FA005');
  }
  return value;
}

function picked(body: Body, field: string, parse: (value: unknown) => string): string[] {
  const value = body[field] ?? [];
  if (!Array.isArray(value) || value.length > MAX_PICKED) throw new AppError('FA005');
  return [...new Set(value.map(parse))];
}

const manufacturer = (value: unknown): string => {
  if (typeof value !== 'string' || value.trim() === '' || value.length > 300) throw new AppError('FA005');
  return value;
};

const curve = (value: unknown): string => {
  if (typeof value !== 'string' || !CURVES.includes(value)) throw new AppError('FA005');
  return value;
};

/** Filtros da tela no formato do banco. Lista vazia não filtra; filial é obrigatória. */
export function parseSuggestionFilters(raw: unknown): string {
  const body = asBody(raw);
  const branches = picked(body, 'branches', requireUuid);
  if (branches.length === 0) throw new AppError('FA005');
  const basis = body.basis ?? 'minimum';
  if (typeof basis !== 'string' || !BASES.includes(basis)) throw new AppError('FA005');
  const ignoreNegative = body.ignoreNegative ?? false;
  if (typeof ignoreNegative !== 'boolean') throw new AppError('FA005');
  const from = optionalDay(body, 'from');
  const to = optionalDay(body, 'to');
  if ((from === null) !== (to === null) || (from !== null && to !== null && from > to)) throw new AppError('FA005');
  return JSON.stringify({
    branches, basis, ignoreNegative, curves: picked(body, 'curves', curve), from, to, q: optionalText(body, 'q', 100)?.trim() || null,
    categories: picked(body, 'categories', requireUuid),
    manufacturers: picked(body, 'manufacturers', manufacturer),
    commissionGroups: picked(body, 'commissionGroups', requireUuid),
    pricingGroups: picked(body, 'pricingGroups', requireUuid),
    priceFamilies: picked(body, 'priceFamilies', requireUuid),
    purchaseGroups: picked(body, 'purchaseGroups', requireUuid),
    suppliers: picked(body, 'suppliers', requireUuid),
  });
}

/**
 * Sugestão de compra da filial pelo estoque mínimo e máximo gravados. O banco confere quem vê e faz a
 * conta; nada é gravado.
 */
@Controller('admin/purchase-suggestion')
@UseGuards(SessionGuard)
export class PurchaseSuggestionController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  /**
   * Produtos a comprar na filial. `supplier` filtra por fornecedor (ou "none", os nunca comprados);
   * `q` busca por nome, código ou código de barras.
   */
  @Get()
  suggestion(@Query('branch') branch: string | undefined, @Query('supplier') supplier: string | undefined, @Query('q') search: string | undefined) {
    const branchId = requireUuid(branch);
    const without = supplier === 'none';
    const supplierId = supplier === undefined || supplier === '' || without ? null : requireUuid(supplier);
    if (search !== undefined && search.length > 100) throw new AppError('FA005');
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.purchase_suggestion($1, $2, $3, $4) AS r', [
          branchId, supplierId, without, search?.trim() || null,
        ])).rows[0].r,
    );
  }

  /** O que dá para marcar em cada filtro, com as filiais em que a pessoa vê a sugestão. */
  @Get('options')
  options() {
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.purchase_suggestion_options() AS r')).rows[0].r,
    );
  }

  /** Uma linha por produto e filial, pela base e pelos filtros marcados. */
  @Post('list')
  @HttpCode(200)
  list(@RequestBody() raw: unknown) {
    const filters = parseSuggestionFilters(raw);
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.purchase_suggestion_list($1::jsonb) AS r', [filters])).rows[0].r,
    );
  }
}
