import { Body as RequestBody, Controller, Delete, Get, HttpCode, Inject, Param, Post, Put, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { CatalogSyncService } from './catalog-sync.service.js';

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

  /** Refazer vínculos: clientes para escolher, as últimas vezes que foi feito e o andamento. */
  @Get('relinks')
  async relinks() {
    return this.database.withContext(async (client) => ({
      groups: (await client.query('SELECT * FROM app.catalog_relink_groups()')).rows,
      runs: (await client.query('SELECT * FROM app.catalog_relink_runs(20)')).rows,
      progress: this.catalog.relinkProgress,
    }));
  }

  /**
   * Tira todos os vínculos com o Catálogo e vincula de novo pela regra de hoje: de um cliente
   * ("groupId") ou de todos ("all"). Com muitos produtos demora: começa em segundo plano e responde na
   * hora; a tela acompanha pelo andamento. started false: já havia um em andamento.
   */
  @Post('relink')
  @HttpCode(202)
  async relink(@RequestBody() rawBody: unknown) {
    const raw = asBody(rawBody).groupId;
    const groupId = raw === 'all' ? null : requireUuid(raw);
    // A função já exige o administrador da plataforma.
    const { rows } = await this.database.withContext((client) =>
      client.query<{ group_id: string; name: string }>('SELECT group_id, name FROM app.catalog_relink_groups()'),
    );
    const groups = rows.filter((row) => groupId === null || row.group_id === groupId.toLowerCase()).map((row) => ({ id: row.group_id, name: row.name }));
    if (groupId !== null && groups.length === 0) throw new AppError('FA006');
    return { started: this.catalog.relinkInBackground(groups) };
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
