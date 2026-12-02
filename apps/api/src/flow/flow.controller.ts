import { Body as RequestBody, Controller, Delete, Get, Header, Headers, HttpCode, Inject, Param, Post, Put, Query, Req, UseGuards } from '@nestjs/common';
import type { RawBodyRequest } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import type { Request } from 'express';
import { SessionGuard } from '../auth/session.guard.js';
import { TerminalGuard } from '../terminals/terminal.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { FlowDeliveryService } from './flow-delivery.service.js';
import { FlowOrderService } from './flow-order.service.js';

/**
 * Chave do Flow de cada filial (cada filial é uma loja no Flow). Quem tem flow.manage cadastra; a
 * chave é conferida no Flow e fica cifrada. A lista mostra só o começo dela e a fila de entregas.
 */
@Controller('admin/flow-keys')
@UseGuards(SessionGuard)
export class FlowKeysController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(FlowDeliveryService) private readonly flow: FlowDeliveryService,
  ) {}

  @Get()
  async list() {
    return this.database.withContext(async (client) => ({
      configured: this.flow.configured,
      branches: (await client.query('SELECT * FROM app.branch_flow_keys()')).rows,
      // Pedidos do Flow recusados nos últimos 7 dias, com o motivo.
      rejections: (await client.query('SELECT * FROM app.flow_order_rejections(7)')).rows,
      // Avisos dos pedidos ao Flow (separação, alteração, pronto, vendido, cancelado) por filial.
      separation: (await client.query('SELECT * FROM app.channel_notice_counts()')).rows,
    }));
  }

  @Put(':branchId')
  async set(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const id = requireUuid(branchId);
    const key = asBody(rawBody).key;
    if (typeof key !== 'string') throw new AppError('FA669');
    return this.flow.setBranchKey(id, key.trim());
  }

  @Delete(':branchId')
  @HttpCode(200)
  async clear(@Param('branchId') branchId: string) {
    const id = requireUuid(branchId);
    await this.database.withContext((client) => client.query('SELECT app.clear_branch_flow_key($1)', [id]));
    return { status: 'ok' };
  }
}

/** Taxa de entrega para o caixa (o Flow calcula). */
@Controller('terminals/flow')
@UseGuards(TerminalGuard)
export class TerminalFlowController {
  constructor(@Inject(FlowDeliveryService) private readonly flow: FlowDeliveryService) {}

  @Post('delivery-fee')
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  fee(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const total = body.total;
    const address = body.address;
    if (
      typeof total !== 'string' || !/^\d{1,8}(\.\d{1,2})?$/.test(total) ||
      (body.paymentType !== 'cash' && body.paymentType !== 'term') ||
      (body.mode !== 'normal' && body.mode !== 'express' && body.mode !== 'scheduled') ||
      typeof address !== 'string' || address.trim().length < 5 || address.length > 500 ||
      (body.scheduledFor !== undefined && body.scheduledFor !== null && (typeof body.scheduledFor !== 'string' || Number.isNaN(Date.parse(body.scheduledFor))))
    ) {
      throw new AppError('FA005');
    }
    return this.flow.deliveryFee({
      total,
      paymentType: body.paymentType,
      mode: body.mode,
      address: address.trim(),
      scheduledFor: typeof body.scheduledFor === 'string' ? body.scheduledFor : undefined,
    });
  }
}

/**
 * Produto da taxa de entrega do grupo (quem configura o Flow escolhe pelo código do produto). Vai
 * para os caixas nos dados da filial.
 */
@Controller('admin/delivery-settings')
@UseGuards(SessionGuard)
export class DeliverySettingsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  get() {
    return this.database.withContext(async (client) => (await client.query('SELECT app.delivery_settings() AS s')).rows[0].s);
  }

  @Put()
  set(@RequestBody() rawBody: unknown) {
    const code = asBody(rawBody).productCode;
    if (code !== null && (typeof code !== 'string' || !/^\d{1,10}$/.test(code.trim()))) throw new AppError('FA005');
    return this.database.withContext(async (client) => {
      // Sem a permissão, nem procura o produto (quem não vê produtos receberia "não encontrado").
      const { rows: allowed } = await client.query<{ ok: boolean }>("SELECT app.has_permission_anywhere('flow.manage') AS ok");
      if (!allowed[0].ok) throw new AppError('FA002');
      let productId: string | null = null;
      if (code !== null) {
        const { rows } = await client.query<{ id: string }>('SELECT id FROM v_product WHERE code = $1', [Number(code.trim())]);
        if (rows.length === 0) throw new AppError('FA006');
        productId = rows[0].id;
      }
      await client.query('SELECT app.set_delivery_fee_product($1)', [productId]);
      return (await client.query('SELECT app.delivery_settings() AS s')).rows[0].s;
    });
  }
}

/**
 * Avisos do Flow (contrato, seção 5): sem sessão, autenticados pela assinatura com a chave da filial.
 * Precisa do corpo cru da requisição (rawBody ligado no main.ts).
 */
@Controller('integrations/flow/branches')
export class FlowWebhookController {
  constructor(@Inject(FlowOrderService) private readonly orders: FlowOrderService) {}

  @Post(':branchId/webhook')
  @HttpCode(200)
  @Throttle({ default: { limit: 120, ttl: 60_000 } })
  receive(
    @Param('branchId') branchId: string,
    @Req() request: RawBodyRequest<Request>,
    @Headers('x-flow-timestamp') timestamp: unknown,
    @Headers('x-flow-signature') signature: unknown,
  ) {
    return this.orders.webhook(branchId, request.rawBody, timestamp, signature);
  }

  /** Cliente pelo CPF (contrato, seção 4b): o Flow chama ao gravar cada pedido. */
  @Post(':branchId/customers/lookup')
  @HttpCode(200)
  @Header('Cache-Control', 'no-store')
  @Throttle({ default: { limit: 300, ttl: 60_000 } })
  customerLookup(
    @Param('branchId') branchId: string,
    @Req() request: RawBodyRequest<Request>,
    @Headers('x-flow-timestamp') timestamp: unknown,
    @Headers('x-flow-signature') signature: unknown,
  ) {
    return this.orders.customerLookup(branchId, request.rawBody, timestamp, signature);
  }

  /** Lista de produtos da filial (contrato, seção 6): leitura assinada como o webhook, corpo vazio. */
  @Get(':branchId/products')
  @Header('Cache-Control', 'no-store')
  // Até 50 páginas por filial, todas as filiais do mesmo endereço do Flow.
  @Throttle({ default: { limit: 600, ttl: 60_000 } })
  products(
    @Param('branchId') branchId: string,
    @Query('limit') limit: unknown,
    @Query('cursor') cursor: unknown,
    @Query('updated_since') updatedSince: unknown,
    @Headers('x-flow-timestamp') timestamp: unknown,
    @Headers('x-flow-signature') signature: unknown,
  ) {
    return this.orders.products(branchId, limit, cursor, timestamp, signature, updatedSince);
  }
}
