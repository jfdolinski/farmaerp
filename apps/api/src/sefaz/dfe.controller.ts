import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { ClientOnly, SessionGuard } from '../auth/session.guard.js';
import { asBody, type Body, optionalText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { DfeService } from './dfe.service.js';

/** Resumos marcados na tela: de 1 a 200, sem repetir. */
function summaryIds(body: Body): string[] {
  const { ids } = body;
  if (!Array.isArray(ids) || ids.length === 0 || ids.length > 200) throw new AppError('FA005');
  return [...new Set(ids.map((id) => requireUuid(id)))];
}

/** Download automático das notas: situação por filial, liga e desliga, ciência da operação e busca pela chave. */
@Controller('admin')
@UseGuards(SessionGuard)
export class DfeController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(DfeService) private readonly dfe: DfeService,
  ) {}

  @Get('dfe/status')
  status() {
    return this.database.withContext(async (client) => (await client.query('SELECT * FROM app.dfe_sync_status()')).rows);
  }

  @Post('branches/:id/dfe')
  @HttpCode(200)
  async setEnabled(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const { enabled } = asBody(rawBody);
    if (typeof enabled !== 'boolean') throw new AppError('FA005');
    await this.database.withContext((client) => client.query('SELECT app.set_dfe_sync($1, $2)', [branchId, enabled]));
    return { status: 'ok' };
  }

  /** Ciência automática: a rotina manifesta a ciência em nome da empresa em cada nota nova da filial. */
  @Post('branches/:id/dfe-awareness')
  @ClientOnly()
  @HttpCode(200)
  async setAutoAwareness(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const { enabled } = asBody(rawBody);
    if (typeof enabled !== 'boolean') throw new AppError('FA005');
    await this.database.withContext((client) => client.query('SELECT app.set_dfe_auto_awareness($1, $2)', [branchId, enabled]));
    return { status: 'ok' };
  }

  /** Confirmação automática: a rotina confirma a operação em nome da empresa ao concluir a conferência. */
  @Post('branches/:id/dfe-confirmation')
  @ClientOnly()
  @HttpCode(200)
  async setAutoConfirmation(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const { enabled } = asBody(rawBody);
    if (typeof enabled !== 'boolean') throw new AppError('FA005');
    await this.database.withContext((client) => client.query('SELECT app.set_dfe_auto_confirmation($1, $2)', [branchId, enabled]));
    return { status: 'ok' };
  }

  /** Situação da Confirmação da Operação da nota, para a etapa depois da conferência. */
  @Get('purchase-invoices/:id/operation-confirmation')
  operationConfirmation(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    return this.database.withContext(
      async (client) =>
        (await client.query<{ c: unknown }>('SELECT app.purchase_operation_confirmation($1) AS c', [invoiceId])).rows[0].c,
    );
  }

  /** Manifestação oficial à Sefaz em nome da empresa: só por pedido na tela, uma nota por vez. */
  @Post('purchase-invoices/:id/operation-confirmation')
  @ClientOnly()
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  confirmOperation(@Param('id') id: string) {
    return this.dfe.confirmOperation(requireUuid(id));
  }

  @Get('purchase-summaries')
  summaries(@Query('branch') branch?: string) {
    const branchId = branch ? requireUuid(branch) : null;
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.list_purchase_summaries($1)', [branchId])).rows,
    );
  }

  /** Tira da lista Aguardando ciência (nada vai à Sefaz). Por isso a plataforma também pode, dentro do cliente. */
  @Post('purchase-summaries/dismiss')
  @HttpCode(200)
  async dismissSummaries(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return { changed: await this.setDismissed(summaryIds(body), true, optionalText(body, 'reason', 500)) };
  }

  @Post('purchase-summaries/restore')
  @HttpCode(200)
  async restoreSummaries(@RequestBody() rawBody: unknown) {
    return { changed: await this.setDismissed(summaryIds(asBody(rawBody)), false, null) };
  }

  private setDismissed(ids: string[], dismissed: boolean, reason: string | null): Promise<number> {
    return this.database.withContext(
      async (client) =>
        (await client.query<{ n: number }>('SELECT app.set_purchase_summaries_dismissed($1::uuid[], $2, $3) AS n', [ids, dismissed, reason]))
          .rows[0].n,
    );
  }

  /** Manifestação oficial à Sefaz em nome da empresa: só por pedido na tela, uma nota por vez. */
  @Post('purchase-summaries/:id/awareness')
  @ClientOnly()
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  awareness(@Param('id') id: string) {
    return this.dfe.giveAwareness(requireUuid(id));
  }

  @Get('purchase-key-requests')
  keyRequests(@Query('branch') branch?: string) {
    const branchId = branch ? requireUuid(branch) : null;
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.purchase_key_requests($1)', [branchId])).rows,
    );
  }

  /**
   * Busca da nota pela chave de acesso. Registra a ciência da operação na Sefaz em nome da empresa
   * e baixa o XML; a rotina tenta de novo até a nota chegar ou a Sefaz recusar.
   */
  @Post('purchase-key-requests')
  @ClientOnly()
  @HttpCode(200)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async requestByKey(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const branchId = requireUuid(body.branchId);
    if (typeof body.accessKey !== 'string' || body.accessKey.length > 80) throw new AppError('FA646');
    const accessKey = body.accessKey;
    const id = await this.database.withContext(
      async (client) =>
        (await client.query<{ id: string }>('SELECT app.request_purchase_by_key($1, $2) AS id', [branchId, accessKey])).rows[0].id,
    );
    this.dfe.kickKeyRequests();
    return { id };
  }
}
