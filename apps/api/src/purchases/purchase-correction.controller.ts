import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, Res, UseGuards } from '@nestjs/common';
import { buildLetterPdf } from '@farmaerp/fiscal-js';
import type { Response } from 'express';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

type Correction = { text: string } | null;

/**
 * Carta de correção pedida ao fornecedor nas notas de entrada (lote ou MS corrigidos na conferência):
 * a pendência da nota, o pedido (texto e PDF), marcar como pedida, dispensar, a lista e o prazo da rede.
 * Regras e permissões no banco.
 */
@Controller('admin')
@UseGuards(SessionGuard)
export class PurchaseCorrectionController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private correction(invoiceId: string): Promise<Correction> {
    return this.database.withContext(async (client) =>
      (await client.query<{ x: Correction }>('SELECT app.purchase_correction($1) AS x', [invoiceId])).rows[0].x,
    );
  }

  /** A pendência da nota ({ correction: null } quando não há). */
  @Get('purchase-invoices/:id/correction')
  async detail(@Param('id') id: string) {
    // email_enabled: a filial da nota envia os pedidos pela conta de e-mail dela (sem isso, o pedido espera na fila).
    const invoiceId = requireUuid(id);
    const [correction, enabled] = await Promise.all([
      this.correction(invoiceId),
      this.database.withContext(async (client) =>
        (await client.query<{ x: boolean }>('SELECT app.purchase_invoice_mail_enabled($1) AS x', [invoiceId])).rows[0].x,
      ),
    ]);
    return { correction, email_enabled: enabled };
  }

  /** O pedido em PDF, para mandar ao fornecedor. */
  @Get('purchase-invoices/:id/correction/pdf')
  async pdf(@Param('id') id: string, @Res() response: Response) {
    const correction = await this.correction(requireUuid(id));
    if (!correction) throw new AppError('FA006');
    const pdf = await buildLetterPdf('Pedido de carta de correção (CC-e)', correction.text);
    response.status(200).type('application/pdf').attachment('Pedido-carta-de-correcao.pdf').send(pdf);
  }

  @Post('purchase-invoices/:id/correction/request')
  @HttpCode(200)
  async request(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.request_purchase_correction($1)', [invoiceId]));
    return { status: 'requested' };
  }

  /** Manda o pedido da carta ao fornecedor pelo WhatsApp, com o PDF; a pendência passa a pedida quando a mensagem sai. */
  @Post('purchase-invoices/:id/correction/whatsapp')
  @HttpCode(200)
  async whatsapp(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.whatsapp_send_correction($1)', [invoiceId]));
    return { status: 'queued' };
  }

  @Post('purchase-invoices/:id/correction/dismiss')
  @HttpCode(200)
  async dismiss(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const reason = requireText(asBody(rawBody), 'reason', 255);
    await this.database.withContext((client) => client.query('SELECT app.dismiss_purchase_correction($1, $2)', [invoiceId, reason]));
    return { status: 'dismissed' };
  }

  /** Pendências das filiais (as abertas e pedidas; com todas=1, também as resolvidas). */
  @Get('purchase-corrections')
  list(@Query('todas') all?: string) {
    return this.database.withContext(async (client) =>
      (await client.query<{ x: unknown }>('SELECT app.purchase_corrections($1) AS x', [all === '1'])).rows[0].x,
    );
  }

  @Get('purchase-correction-setting')
  setting() {
    return this.database.withContext(async (client) => (await client.query<{ x: unknown }>('SELECT app.purchase_correction_setting() AS x')).rows[0].x);
  }

  @Post('purchase-correction-setting')
  @HttpCode(200)
  async setSetting(@RequestBody() rawBody: unknown) {
    const days = asBody(rawBody).reminderDays;
    if (typeof days !== 'number' || !Number.isInteger(days)) throw new AppError('FA005');
    await this.database.withContext((client) => client.query('SELECT app.set_purchase_correction_days($1)', [days]));
    return { reminderDays: days };
  }
}
