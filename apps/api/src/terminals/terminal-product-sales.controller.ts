import { Controller, Get, Inject, Param, Query, UseGuards } from '@nestjs/common';
import { requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { TerminalGuard } from './terminal.guard.js';

/**
 * Últimas vendas do produto na janela do desconto (com internet): as 10 mais recentes da filial do
 * terminal, com o desconto manual de cada uma. Quem está no caixa vai em userId; o banco confere.
 */
@Controller('terminals/product-sales')
@UseGuards(TerminalGuard)
export class TerminalProductSalesController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get(':productId')
  list(@Param('productId') productId: string, @Query('userId') userId: unknown) {
    const product = requireUuid(productId);
    const user = requireUuid(userId);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ result: unknown }>('SELECT app.pdv_product_sales($1, $2) AS result', [user, product]);
      return rows[0].result;
    });
  }
}
