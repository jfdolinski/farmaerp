import { Body as RequestBody, Controller, Delete, Get, Headers, HttpCode, Inject, Param, Post, Put, Req, UseGuards } from '@nestjs/common';
import type { RawBodyRequest } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import type { Request } from 'express';
import { SessionGuard } from '../auth/session.guard.js';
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
}
