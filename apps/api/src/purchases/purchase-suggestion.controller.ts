import { Controller, Get, Inject, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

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
}
