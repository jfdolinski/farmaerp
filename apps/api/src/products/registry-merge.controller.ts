import { Body as RequestBody, Controller, Get, Inject, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const KINDS = ['department', 'category', 'subcategory', 'commission', 'pricing', 'price_family', 'purchase', 'customer_group', 'manufacturer'];

/** Tipo, quem fica e quem sai. As regras (mesmo tipo, mesmo grupo) ficam no banco (FA300). */
function choice(rawBody: unknown): [string, string, string[]] {
  const body = asBody(rawBody);
  const { kind, keep, remove } = body;
  if (typeof kind !== 'string' || !KINDS.includes(kind)) throw new AppError('FA300');
  if (typeof keep !== 'string' || keep.length === 0 || keep.length > 120) throw new AppError('FA300');
  if (!Array.isArray(remove) || remove.length === 0 || remove.length > 200) throw new AppError('FA300');
  if (remove.some((item) => typeof item !== 'string' || item.length === 0 || item.length > 120)) throw new AppError('FA300');
  return [kind, keep, remove as string[]];
}

/** Mesclagem de cadastros repetidos: opções, prévia, mesclagem e histórico. */
@Controller('admin/registry-merge')
@UseGuards(SessionGuard)
export class RegistryMergeController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get('options')
  options(@Query('tipo') kind?: string) {
    if (typeof kind !== 'string' || !KINDS.includes(kind)) throw new AppError('FA300');
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: unknown }>('SELECT app.registry_merge_options($1) AS r', [kind]);
      return rows[0].r;
    });
  }

  @Get('history')
  history() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: unknown }>('SELECT app.registry_merge_history() AS r');
      return rows[0].r;
    });
  }

  @Post('preview')
  preview(@RequestBody() rawBody: unknown) {
    const args = choice(rawBody);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: unknown }>('SELECT app.registry_merge_preview($1, $2, $3) AS r', args);
      return rows[0].r;
    });
  }

  @Post()
  merge(@RequestBody() rawBody: unknown) {
    const args = choice(rawBody);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: unknown }>('SELECT app.merge_registries($1, $2, $3) AS r', args);
      return rows[0].r;
    });
  }
}
