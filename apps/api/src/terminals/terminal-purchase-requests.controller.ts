import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { TerminalGuard } from './terminal.guard.js';

/**
 * Anotações de compra e encomendas de cliente no caixa (só com internet): as pendentes da filial do
 * terminal e a entrega da encomenda ao cliente. Quem está no caixa vai em userId; o banco confere a
 * permissão de lançar anotações e encomendas. O lançamento em si sobe pela fila do terminal
 * (purchase_request), para funcionar sem internet.
 */
@Controller('terminals/purchase-requests')
@UseGuards(TerminalGuard)
export class TerminalPurchaseRequestsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private run(sql: string, params: unknown[]) {
    return this.database.withContext(async (client) => (await client.query<{ result: unknown }>(sql, params)).rows[0].result);
  }

  @Get()
  list(@Query('userId') userId: unknown) {
    return this.run('SELECT app.pdv_purchase_requests($1) AS result', [requireUuid(userId)]);
  }

  @Post(':id/deliver')
  @HttpCode(200)
  deliver(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const requestId = requireUuid(id);
    return this.run('SELECT app.pdv_purchase_request_deliver($1, $2) AS result', [requireUuid(asBody(rawBody).userId), requestId]);
  }
}
