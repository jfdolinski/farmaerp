import { Body as RequestBody, Controller, HttpCode, Inject, Post, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from '../terminals/terminal.guard.js';
import { CatalogSyncService } from './catalog-sync.service.js';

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
    const body = asBody(rawBody);
    if (!Array.isArray(body.productIds) || body.productIds.length < 1 || body.productIds.length > 200) throw new AppError('FA005');
    const productIds = [...new Set(body.productIds.map(requireUuid))];
    const branchId = body.branchId === undefined || body.branchId === null ? null : requireUuid(body.branchId);
    return this.catalog.competitorPrices(productIds, branchId);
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
