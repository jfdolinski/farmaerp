import {
  codeFromDbError,
  FALLBACK_CODE,
  getError,
} from '@farmaerp/error-catalog';
import {
  Body as RequestBody,
  Controller,
  Get,
  HttpCode,
  Inject,
  Post,
  Query,
  UseGuards,
} from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, Body, optionalText, requireUuid } from '../common/parse.js';
import { DatabaseService, DbClient } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

/** As mudanças de até 500 produtos passam do limite padrão do JSON: tipo próprio, limite maior. */
export const PRODUCT_SHEET_CONTENT_TYPE =
  'application/vnd.suri.product-sheet+json';

/** Valor de filtro que acha o que está sem preencher. */
const EMPTY = 'vazio';
const SORTS = ['name', 'code', 'manufacturer', 'category', 'price', 'status'];
const KINDS = ['resale', 'internal_use', 'gift', 'fixed_asset', 'service'];
const STATUSES = ['active', 'on_order', 'blocked', 'inactive'];
const MAX_TEXT = 1000;

interface SheetRow {
  id: string;
}
interface SaveResult {
  saved: number;
  errors: {
    product_id: string;
    field: string | null;
    code: string;
    constraint?: string | null;
  }[];
}

function text(value: unknown, max = 200): string {
  if (value === undefined) return '';
  if (typeof value !== 'string' || value.length > max)
    throw new AppError('FA005');
  return value;
}

function option(value: unknown, allowed: string[]): string {
  const chosen = text(value, 20);
  if (chosen !== '' && !allowed.includes(chosen)) throw new AppError('FA005');
  return chosen;
}

function count(value: unknown, fallback: number, max: number): number {
  const digits = text(value, 9);
  if (digits === '') return fallback;
  if (!/^\d+$/.test(digits) || Number(digits) > max)
    throw new AppError('FA005');
  return Number(digits);
}

const scalar = (value: unknown): boolean =>
  value === null ||
  typeof value === 'boolean' ||
  (typeof value === 'number' && Number.isFinite(value)) ||
  (typeof value === 'string' && value.length <= MAX_TEXT);

function scalars(value: unknown): Body {
  const body = asBody(value);
  if (!Object.values(body).every(scalar)) throw new AppError('FA005');
  return body;
}

/** Só o formato: os campos aceitos, o limite de produtos e as regras de cada valor ficam no banco. */
function sheetItem(value: unknown) {
  const body = asBody(value);
  const version =
    typeof body.version === 'number' ? String(body.version) : body.version;
  if (typeof version !== 'string' || !/^\d{1,18}$/.test(version))
    throw new AppError('FA005');
  return {
    id: requireUuid(body.id).toLowerCase(),
    version,
    changes: scalars(body.changes),
    was: scalars(body.was ?? {}),
  };
}

const rowsOf = async (client: DbClient, ids: string[]) =>
  (
    await client.query<{ r: SheetRow[] }>(
      'SELECT app.product_sheet_rows($1::uuid[]) AS r',
      [ids],
    )
  ).rows[0].r;

/** Manutenção de produtos em planilha. As regras e as permissões ficam no banco. */
@Controller('admin/product-sheet')
@UseGuards(SessionGuard)
export class ProductSheetController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  /** Uma página da planilha: {total, offset, items}. "vazio" em fabricante e departamento acha o que falta. */
  @Get()
  page(
    @Query('q') query?: string,
    @Query('fabricante') manufacturer?: string,
    @Query('departamento') department?: string,
    @Query('tipo') kind?: string,
    @Query('situacao') status?: string,
    @Query('ordem') sort?: string,
    @Query('desc') desc?: string,
    @Query('inicio') offset?: string,
    @Query('limite') limit?: string,
  ) {
    const filters: Record<string, string | null> = { q: text(query) };
    const maker = text(manufacturer);
    if (maker) filters.manufacturer = maker === EMPTY ? null : maker;
    const chosen = text(department);
    if (chosen)
      filters.department = chosen === EMPTY ? null : requireUuid(chosen);
    const kindFilter = option(kind, KINDS);
    if (kindFilter) filters.kind = kindFilter;
    const statusFilter = option(status, STATUSES);
    if (statusFilter) filters.status = statusFilter;
    const params = [
      JSON.stringify(filters),
      option(sort, SORTS) || 'name',
      desc === '1',
      count(offset, 0, 10_000_000),
      count(limit, 200, 500),
    ];
    return this.database.withContext(
      async (client) =>
        (
          await client.query<{ s: unknown }>(
            'SELECT app.product_sheet($1::jsonb, $2, $3, $4, $5) AS s',
            params,
          )
        ).rows[0].s,
    );
  }

  /** O que a pessoa pode alterar na rede e os fabricantes que já existem. */
  @Get('options')
  options() {
    return this.database.withContext(
      async (client) =>
        (
          await client.query<{ o: unknown }>(
            'SELECT app.product_sheet_options() AS o',
          )
        ).rows[0].o,
    );
  }

  /**
   * Grava as mudanças: tudo ou nada. Com erro na planilha, responde 200 com saved = 0 e a lista de
   * todos os erros, por produto e campo, com o texto do catálogo. `rows` traz como os produtos
   * ficaram: os salvos ou, quando outra pessoa mudou algum, os dados de agora desses.
   */
  @Post()
  @HttpCode(200)
  save(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (!Array.isArray(body.items)) throw new AppError('FA005');
    const items = body.items.map(sheetItem);
    const reason = optionalText(body, 'reason', 500);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: SaveResult }>(
        'SELECT app.save_product_sheet($1::jsonb, $2) AS r',
        [JSON.stringify(items), reason],
      );
      const { saved, errors } = rows[0].r;
      const stale = [
        ...new Set(
          errors
            .filter((error) => error.code === 'FA390')
            .map((error) => error.product_id),
        ),
      ];
      return {
        saved,
        errors: errors.map(({ product_id, field, code, constraint }) => {
          const entry = getError(
            codeFromDbError({ code, constraint }) ??
              (code.startsWith('22') ? 'FA005' : FALLBACK_CODE),
          );
          return {
            product_id,
            field,
            code: entry.code,
            message: entry.message,
            action: entry.action,
          };
        }),
        rows: await rowsOf(
          client,
          errors.length === 0 ? items.map((item) => item.id) : stale,
        ),
      };
    });
  }
}
