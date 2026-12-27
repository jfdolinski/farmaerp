import { Body as RequestBody, Controller, Get, HttpCode, Inject, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from '../terminals/terminal.guard.js';
import { CatalogSyncService } from './catalog-sync.service.js';
import { digestPrices } from './competitor-prices.js';

function parseLookup(rawBody: unknown): { productIds: string[]; branchId: string | null } {
  const body = asBody(rawBody);
  if (!Array.isArray(body.productIds) || body.productIds.length < 1 || body.productIds.length > 200) throw new AppError('FA005');
  return {
    productIds: [...new Set(body.productIds.map(requireUuid))],
    branchId: body.branchId === undefined || body.branchId === null ? null : requireUuid(body.branchId),
  };
}

/**
 * Preços da concorrência na retaguarda (cadastro do produto e preços depois da entrada), consultados
 * na hora no Catálogo. Corpo: { productIds: [até 200], branchId?: filial cuja cidade vem primeiro }.
 */
@Controller('catalog/competitor-prices')
@UseGuards(SessionGuard)
export class CompetitorPricesController {
  constructor(@Inject(CatalogSyncService) private readonly catalog: CatalogSyncService) {}

  @Post()
  @HttpCode(200)
  find(@RequestBody() rawBody: unknown) {
    const { productIds, branchId } = parseLookup(rawBody);
    return this.catalog.competitorPrices(productIds, branchId);
  }

  /** Só o resumo (menor, média, maior, quantidade e data) dos produtos que têm preço. Mesmo corpo. */
  @Post('summary')
  @HttpCode(200)
  async summary(@RequestBody() rawBody: unknown) {
    const { productIds, branchId } = parseLookup(rawBody);
    const { city, state, items } = await this.catalog.competitorPrices(productIds, branchId);
    return { city, state, items: digestPrices(items) };
  }
}

/**
 * Análise de preço: os produtos com estoque na filial (sem ela, a primeira da pessoa), para a tela
 * consultar os preços da concorrência em lotes. O banco confere a permissão e quem vê o custo.
 */
@Controller('admin/price-analysis')
@UseGuards(SessionGuard)
export class PriceAnalysisController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  products(@Query('branch') branch: string | undefined) {
    const branchId = branch === undefined || branch === '' ? null : requireUuid(branch);
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.price_analysis($1) AS r', [branchId])).rows[0].r,
    );
  }
}

/** No PDV, só com internet: os preços da concorrência de um produto. Corpo: { operatorId, productId }. */
@Controller('terminals/competitor-prices')
@UseGuards(TerminalGuard)
export class TerminalCompetitorPricesController {
  constructor(@Inject(CatalogSyncService) private readonly catalog: CatalogSyncService) {}

  @Post()
  @HttpCode(200)
  find(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.catalog.terminalCompetitorPrices(requireUuid(body.operatorId), requireUuid(body.productId));
  }
}
