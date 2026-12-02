import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, UseGuards } from '@nestjs/common';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { FlowDeliveryService } from '../flow/flow-delivery.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from './terminal.guard.js';

/**
 * Controle de entregas no caixa (com internet): a lista da loja (as que esperam a baixa e as do dia,
 * com a situação do Flow) e o início da baixa, que prende a entrega ao turno deste terminal. A baixa
 * em si sobe pela sincronização ('delivery_settlement').
 */
@Controller('terminals/deliveries')
@UseGuards(TerminalGuard)
export class TerminalDeliveriesController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(FlowDeliveryService) private readonly flow: FlowDeliveryService,
  ) {}

  @Get()
  list() {
    return this.database.withContext(async (client) => (await client.query('SELECT app.pdv_deliveries() AS r')).rows[0].r);
  }

  /**
   * Corrigir endereço da entrega parada no Flow (endereço não achado no mapa): o endereço no formato do
   * mapa e a referência (com o complemento). Quem está no caixa vai em userId.
   */
  @Post(':id/address')
  @HttpCode(200)
  correctAddress(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const deliveryId = requireUuid(id);
    const userId = requireUuid(body.userId);
    const address = typeof body.address === 'string' ? body.address.trim() : '';
    const reference = body.reference === undefined || body.reference === null ? null : body.reference;
    if (address.length < 5 || address.length > 300 || (reference !== null && (typeof reference !== 'string' || reference.length > 200))) {
      throw new AppError('FA012');
    }
    return this.flow.correctAddress({ userId, deliveryId, address, reference: reference === null ? null : reference.trim() || null });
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
