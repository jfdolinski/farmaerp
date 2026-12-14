import {
  Body as RequestBody,
  Controller,
  Get,
  HttpCode,
  Inject,
  Param,
  Patch,
  Post,
  Put,
  Query,
  UseGuards,
} from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { CatalogSyncService } from '../catalog/catalog-sync.service.js';
import { asBody, optionalText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { readCertificate } from './certificate.js';
import { seal } from './secret-box.js';

// Um A1 tem poucos KB; o limite evita gastar a API abrindo arquivos que não são certificado.
const MAX_PFX_BASE64 = 64_000;
const BASE64 = /^[A-Za-z0-9+/]+={0,2}$/;
const CSC_TOKEN = /^[0-9A-Za-z-]{1,36}$/;
const MAX_COPY_TARGETS = 500;
const OPERATION_FIELDS = [
  'name',
  'direction',
  'kind',
  'movesStock',
  'generatesFinance',
  'updatesCost',
  'purpose',
  'requiresReference',
  'isActive',
  'cfops',
];

/** Texto da busca nas tabelas fiscais: até 100 caracteres. */
const tableQuery = (value?: string) => (typeof value === 'string' ? value.trim().slice(0, 100) : '');

const isWholeNumber = (value: unknown, limit: number): value is number =>
  typeof value === 'number' && Number.isInteger(value) && Math.abs(value) <= limit;

/** Configuração fiscal. Quem altera o quê é decidido no banco, filial por filial. */
@Controller('admin/fiscal')
@UseGuards(SessionGuard)
export class FiscalController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(CatalogSyncService) private readonly catalog: CatalogSyncService,
  ) {}

  @Get()
  overview() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.fiscal_overview()');
      return rows;
    });
  }

  @Get('tax-coverage')
  taxCoverage() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.tax_coverage()');
      return rows;
    });
  }

  /** Situação das tabelas de NCM e NBS baixadas do Catálogo. */
  @Get('tables')
  tables() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.fiscal_tables_status()');
      return { configured: this.catalog.configured, tables: rows };
    });
  }

  /** Baixa as tabelas de NCM e NBS do Catálogo na hora (em segundo plano); a tela acompanha pela situação. */
  @Post('tables/refresh')
  @HttpCode(202)
  async refreshTables() {
    await this.database.withContext((client) => client.query('SELECT app.require_fiscal_tables_refresh()'));
    if (!this.catalog.configured) throw new AppError('FA228');
    this.catalog.refreshTables();
    return { started: true };
  }

  /** Busca na tabela de NCM (código ou descrição); "usados" fica só com os NCMs dos produtos do grupo. */
  @Get('ncm')
  ncmSearch(@Query('q') query?: string, @Query('usados') used?: string) {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.fiscal_ncm_search($1, $2)', [
        tableQuery(query),
        used === '1',
      ]);
      return rows;
    });
  }

  /** Um NCM: a regra de cada estado e os produtos do grupo que usam o código. */
  @Get('ncm/:code')
  ncmDetail(@Param('code') code: string) {
    return this.tableDetail('SELECT app.fiscal_ncm_detail($1) AS detail', code, /^\d{8}$/);
  }

  /** Busca na tabela de NBS, como a do NCM. */
  @Get('nbs')
  nbsSearch(@Query('q') query?: string, @Query('usados') used?: string) {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.fiscal_nbs_search($1, $2)', [
        tableQuery(query),
        used === '1',
      ]);
      return rows;
    });
  }

  /** Uma NBS: os valores, as alíquotas por município e os produtos do grupo. */
  @Get('nbs/:code')
  nbsDetail(@Param('code') code: string) {
    return this.tableDetail('SELECT app.fiscal_nbs_detail($1) AS detail', code, /^\d{9}$/);
  }

  private tableDetail(sql: string, code: string, format: RegExp) {
    if (!format.test(code)) throw new AppError('FA006');
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ detail: unknown }>(sql, [code]);
      return rows[0].detail;
    });
  }

  /** Produtos da filial cuja tributação pelo NCM não vale, com o motivo (até 200). */
  @Get('branches/:id/catalog-tax-problems')
  catalogTaxProblems(@Param('id') id: string) {
    const branchId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.catalog_tax_problems($1)', [branchId]);
      return rows;
    });
  }

  /** Cadastro de operações (natureza da operação) do grupo, com os parâmetros e os CFOP de cada uma. */
  @Get('operations')
  operations() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ data: unknown }>('SELECT app.fiscal_operations() AS data');
      return rows[0].data;
    });
  }

  @Post('operations')
  createOperation(@RequestBody() body: unknown) {
    return this.saveOperation(null, body);
  }

  @Put('operations/:id')
  @HttpCode(200)
  updateOperation(@Param('id') id: string, @RequestBody() body: unknown) {
    return this.saveOperation(requireUuid(id), body);
  }

  /** Grava a conversão de um CFOP do fornecedor para o CFOP de entrada; sem entryCfop, tira a conversão. */
  @Put('cfop-entry-map')
  @HttpCode(200)
  async saveCfopEntryMap(@RequestBody() raw: unknown) {
    const body = asBody(raw);
    const cfop = (value: unknown) => (typeof value === 'string' && value !== '' ? value.slice(0, 10) : null);
    await this.database.withContext((client) =>
      client.query('SELECT app.save_cfop_entry_map($1, $2)', [cfop(body.supplierCfop), cfop(body.entryCfop)]),
    );
    return { status: 'ok' };
  }

  /** Só repassa os campos do cadastro: quem valida os valores é o banco. */
  private saveOperation(id: string | null, raw: unknown) {
    const body = asBody(raw);
    const data = Object.fromEntries(OPERATION_FIELDS.filter((field) => field in body).map((field) => [field, body[field]]));
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.save_fiscal_operation($1, $2::jsonb) AS id', [
        id,
        JSON.stringify(data),
      ]);
      return { id: rows[0].id };
    });
  }

  @Get('nfce')
  nfce() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.nfce_settings()');
      return rows;
    });
  }

  /** "Emitir NFC-e" da filial: ligado, ambiente (1 produção, 2 homologação) e prazo da contingência. */
  @Put('branches/:id/nfce')
  async setNfce(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const { enabled, environment, contingencyHours } = asBody(rawBody);
    if (typeof enabled !== 'boolean' || !isWholeNumber(environment, 32767) || !isWholeNumber(contingencyHours, 32767)) {
      throw new AppError('FA728');
    }
    await this.database.withContext((client) =>
      client.query('SELECT app.set_branch_nfce($1, $2, $3::smallint, $4::smallint)', [
        branchId, enabled, environment, contingencyHours,
      ]),
    );
    return { status: 'ok' };
  }

  @Get('series')
  series() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.list_terminal_series()');
      return rows;
    });
  }

  @Patch('series/:id')
  async setSeries(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const seriesId = requireUuid(id);
    const { series, initialNumber } = asBody(rawBody);
    // Valor fora dos limites do tipo nem chega ao banco; os limites da regra ficam lá.
    if (!isWholeNumber(series, 2_147_483_647) || !isWholeNumber(initialNumber, 9_999_999_999)) {
      throw new AppError('FA919');
    }
    await this.database.withContext((client) =>
      client.query('SELECT app.set_terminal_series($1, $2, $3)', [seriesId, series, initialNumber]),
    );
    return { status: 'ok' };
  }

  @Patch('companies/:id/regime')
  async setRegime(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const companyId = requireUuid(id);
    const { regime, ibsCbs } = asBody(rawBody);
    if (typeof regime !== 'number' || !Number.isInteger(regime) || Math.abs(regime) > 32767) {
      throw new AppError('FA917');
    }
    // IBS/CBS da reforma na nota: vazio mantém o que está.
    if (ibsCbs !== undefined && typeof ibsCbs !== 'boolean') throw new AppError('FA005');
    await this.database.withContext((client) =>
      client.query('SELECT app.set_company_tax_regime($1, $2::smallint, $3)', [companyId, regime, ibsCbs ?? null]),
    );
    return { status: 'ok' };
  }

  @Patch('branches/:id/state-registration')
  async setStateRegistration(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const registration = optionalText(asBody(rawBody), 'stateRegistration', 30);
    await this.database.withContext((client) =>
      client.query('SELECT app.set_branch_state_registration($1, $2)', [branchId, registration]),
    );
    return { status: 'ok' };
  }

  /** O arquivo e a senha só existem abertos aqui, durante esta chamada. */
  @Post('branches/:id/certificate')
  setCertificate(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const { file, password } = asBody(rawBody);
    if (
      typeof file !== 'string' ||
      typeof password !== 'string' ||
      file.length > MAX_PFX_BASE64 ||
      !BASE64.test(file)
    ) {
      throw new AppError('FA912');
    }
    return this.database.withContext(async (client) => {
      // Permissão antes de tudo: quem não pode atualizar não chega a abrir arquivo nenhum.
      const { rows: [branch] } = await client.query<{ company_id: string }>(
        `SELECT (app.require_branch_permission('fiscal.certificate', $1)).company_id AS company_id`,
        [branchId],
      );
      const pfx = Buffer.from(file, 'base64');
      const info = readCertificate(pfx, password);
      const context = `certificate:${branch.company_id}`;
      const { rows } = await client.query<{ id: string }>(
        'SELECT app.set_branch_certificate($1, $2::jsonb, $3, $4) AS id',
        [branchId, JSON.stringify(info), seal(pfx, context), seal(Buffer.from(password, 'utf8'), context)],
      );
      return {
        id: rows[0].id,
        subjectName: info.subjectName,
        cnpj: info.cnpj,
        validTo: info.validTo,
      };
    });
  }

  @Post('branches/:id/certificate/copy')
  @HttpCode(200)
  copyCertificate(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const { targets } = asBody(rawBody);
    if (!Array.isArray(targets) || targets.length === 0 || targets.length > MAX_COPY_TARGETS) {
      throw new AppError('FA005');
    }
    const targetIds = targets.map((target) => requireUuid(target));
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ copied: number }>(
        'SELECT app.copy_branch_certificate($1, $2) AS copied',
        [branchId, targetIds],
      );
      return { copied: rows[0].copied };
    });
  }

  @Put('branches/:id/csc')
  setCsc(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const { cscId, token } = asBody(rawBody);
    if (typeof cscId !== 'string' || typeof token !== 'string' || !CSC_TOKEN.test(token.trim())) {
      throw new AppError('FA916');
    }
    return this.database.withContext(async (client) => {
      await client.query(`SELECT app.require_branch_permission('fiscal.certificate', $1)`, [branchId]);
      const sealed = seal(Buffer.from(token.trim(), 'utf8'), `csc:${branchId}`);
      const { rows } = await client.query<{ id: string }>(
        'SELECT app.set_branch_csc($1, $2, $3) AS id',
        [branchId, cscId, sealed],
      );
      return { id: rows[0].id };
    });
  }
}
