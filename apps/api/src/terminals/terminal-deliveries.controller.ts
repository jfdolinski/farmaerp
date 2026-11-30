import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, UseGuards } from '@nestjs/common';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { TerminalGuard } from './terminal.guard.js';

/**
 * Controle de entregas no caixa (com internet): a lista da loja (as que esperam a baixa e as do dia,
 * com a situação do Flow) e o início da baixa, que prende a entrega ao turno deste terminal. A baixa
 * em si sobe pela sincronização ('delivery_settlement').
 */
@Controller('terminals/deliveries')
@UseGuards(TerminalGuard)
export class TerminalDeliveriesController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list() {
    return this.database.withContext(async (client) => (await client.query('SELECT app.pdv_deliveries() AS r')).rows[0].r);
  }

  @Post(':id/claim')
  @HttpCode(200)
  claim(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const deliveryId = requireUuid(id);
    const sessionId = requireUuid(asBody(rawBody).cashSessionId);
    return this.database.withContext(
      async (client) => (await client.query('SELECT app.pdv_delivery_claim($1, $2) AS r', [deliveryId, sessionId])).rows[0].r,
    );
  }
}
