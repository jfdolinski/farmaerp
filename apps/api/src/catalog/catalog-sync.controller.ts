import { Body as RequestBody, Controller, Delete, Get, HttpCode, Inject, Param, Post, Put, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { CatalogSyncService } from './catalog-sync.service.js';

interface RelinkResult {
  groupId: string;
  name: string;
  unlinked: number;
  relinked: number;
  withoutCatalog: number;
  hasKey: boolean;
}

/** Cópia do Catálogo externo, na Plataforma: situação e "Atualizar agora". Só o administrador da plataforma. */
@Controller('platform/catalog-sync')
@UseGuards(SessionGuard)
export class CatalogSyncController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(CatalogSyncService) private readonly catalog: CatalogSyncService,
  ) {}

  @Get()
  async status() {
    const status = await this.database.withContext(async (client) => (await client.query('SELECT app.catalog_sync_status() AS s')).rows[0].s);
    return { configured: this.catalog.configured, ...status };
  }

  /** Atualiza todos os vinculados (dados e tributação) em segundo plano e responde na hora; a tela acompanha pela situação. */
  @Post('run')
  @HttpCode(202)
  async run() {
    await this.database.withContext((client) => client.query('SELECT app.require_platform_admin()'));
    if (!this.catalog.configured) throw new AppError('FA228');
    await this.catalog.refreshEverything();
    return { started: true };
  }

  /** Refazer vínculos: clientes para escolher e as últimas vezes que foi feito. */
  @Get('relinks')
  async relinks() {
    return this.database.withContext(async (client) => ({
      groups: (await client.query('SELECT * FROM app.catalog_relink_groups()')).rows,
      runs: (await client.query('SELECT * FROM app.catalog_relink_runs(20)')).rows,
    }));
  }

  /**
   * Tira todos os vínculos com o Catálogo e vincula de novo pela regra de hoje: de um cliente
   * ("groupId") ou de todos ("all"), cada cliente na sua própria transação.
   */
  @Post('relink')
  @HttpCode(200)
  async relink(@RequestBody() rawBody: unknown) {
    const groupId = asBody(rawBody).groupId;
    let groups: string[];
    if (groupId === 'all') {
      groups = await this.database.withContext(async (client) =>
        (await client.query<{ group_id: string }>('SELECT group_id FROM app.catalog_relink_groups()')).rows.map((row) => row.group_id),
      );
    } else {
      groups = [requireUuid(groupId)];
    }
    const results: RelinkResult[] = [];
    for (const id of groups) {
      results.push(await this.database.withContext(async (client) => (await client.query('SELECT app.catalog_relink($1) AS r', [id])).rows[0].r as RelinkResult));
    }
    const total = (key: 'unlinked' | 'relinked' | 'withoutCatalog') => results.reduce((sum, row) => sum + row[key], 0);
    return { results, unlinked: total('unlinked'), relinked: total('relinked'), withoutCatalog: total('withoutCatalog') };
  }
}

/**
 * Chave do Catálogo de cada filial (cada filial é uma empresa no Catálogo, cobrada pelo que
 * consulta). Quem cuida do certificado da filial cadastra; a chave é conferida no Catálogo e fica
 * cifrada. A lista mostra só o começo dela.
 */
@Controller('admin/catalog-keys')
@UseGuards(SessionGuard)
export class CatalogKeysController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(CatalogSyncService) private readonly catalog: CatalogSyncService,
  ) {}

  @Get()
  async list() {
    const rows = await this.database.withContext(async (client) => (await client.query('SELECT * FROM app.branch_catalog_keys()')).rows);
    return { configured: this.catalog.configured, branches: rows };
  }

  @Put(':branchId')
  async set(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const id = requireUuid(branchId);
    const key = asBody(rawBody).key;
    if (typeof key !== 'string') throw new AppError('FA231');
    if (!this.catalog.configured) throw new AppError('FA228');
    return this.catalog.setBranchKey(id, key.trim());
  }

  @Delete(':branchId')
  @HttpCode(200)
  async clear(@Param('branchId') branchId: string) {
    const id = requireUuid(branchId);
    await this.database.withContext((client) => client.query('SELECT app.clear_branch_catalog_key($1)', [id]));
    return { status: 'ok' };
  }
}
