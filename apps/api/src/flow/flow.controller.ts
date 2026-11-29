import { Body as RequestBody, Controller, Delete, Get, HttpCode, Inject, Param, Put, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { FlowDeliveryService } from './flow-delivery.service.js';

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
    const rows = await this.database.withContext(async (client) => (await client.query('SELECT * FROM app.branch_flow_keys()')).rows);
    return { configured: this.flow.configured, branches: rows };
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
