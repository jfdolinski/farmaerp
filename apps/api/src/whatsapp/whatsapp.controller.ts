import { Body as RequestBody, Controller, Delete, Get, Headers, HttpCode, Inject, Param, Post, Put, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { WEBHOOK_HEADER } from './evolution-client.js';
import { WhatsappService } from './whatsapp.service.js';

const DATE = /^\d{4}-\d{2}-\d{2}$/;
const optional = (value: string | undefined, pattern: RegExp): string | null => {
  if (value === undefined || value === '') return null;
  if (!pattern.test(value)) throw new AppError('FA005');
  return value;
};
const stringOrNull = (value: unknown, code: string): string | null => {
  if (value === undefined || value === null) return null;
  if (typeof value !== 'string') throw new AppError(code);
  return value;
};

/**
 * Administração › WhatsApp: o número de cada filial, os limites de envio, a fila e quem não quer
 * receber. As regras e as permissões (whatsapp.manage) ficam no banco.
 */
@Controller('admin/whatsapp')
@UseGuards(SessionGuard)
export class WhatsappController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(WhatsappService) private readonly whatsapp: WhatsappService,
  ) {}

  private one<T>(sql: string, params: unknown[] = []): Promise<T> {
    return this.database.withContext(async (client) => (await client.query<{ x: T }>(sql, params)).rows[0].x);
  }

  @Get()
  async overview() {
    return this.database.withContext(async (client) => ({
      configured: this.whatsapp.configured,
      branches: (await client.query('SELECT app.whatsapp_branches() AS x')).rows[0].x,
      blocked: (await client.query('SELECT app.whatsapp_blocked() AS x')).rows[0].x,
    }));
  }

  @Get('messages')
  messages(@Query('from') from?: string, @Query('to') to?: string, @Query('branchId') branchId?: string, @Query('status') status?: string) {
    return this.one('SELECT app.whatsapp_messages($1::date, $2::date, $3, $4) AS x', [
      optional(from, DATE), optional(to, DATE), branchId ? requireUuid(branchId) : null, optional(status, /^[a-z]{2,10}$/),
    ]);
  }

  @Post('messages/:id/cancel')
  @HttpCode(200)
  async cancel(@Param('id') id: string) {
    await this.one('SELECT app.whatsapp_cancel($1) AS x', [requireUuid(id)]);
    return { status: 'ok' };
  }

  @Post('blocked')
  async block(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return { id: await this.one<string>('SELECT app.whatsapp_block($1, $2) AS x', [stringOrNull(body.phone, 'FA367'), stringOrNull(body.reason, 'FA367')]) };
  }

  @Delete('blocked/:id')
  @HttpCode(200)
  async unblock(@Param('id') id: string) {
    await this.one('SELECT app.whatsapp_unblock($1) AS x', [requireUuid(id)]);
    return { status: 'ok' };
  }

  /** Mensagem avulsa pelo cadastro: o que a tela precisa saber do cliente ou do fornecedor. */
  @Get('recipients/:target/:id')
  recipient(@Param('target') target: string, @Param('id') id: string) {
    return this.one('SELECT app.whatsapp_recipient($1, $2) AS x', [target, requireUuid(id)]);
  }

  /** Uma mensagem para uma pessoa, pelo telefone do cadastro. Entra na fila da filial escolhida. */
  @Post('recipients/:target/:id/messages')
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  async sendTo(@Param('target') target: string, @Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (typeof body.branchId !== 'string') throw new AppError('FA005');
    return {
      id: await this.one<string>('SELECT app.whatsapp_send($1, $2, $3, $4) AS x', [
        requireUuid(body.branchId), target, requireUuid(id), stringOrNull(body.text, 'FA368'),
      ]),
    };
  }

  @Put(':branchId')
  async save(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    await this.one('SELECT app.whatsapp_save($1, $2::jsonb) AS x', [requireUuid(branchId), JSON.stringify(asBody(rawBody))]);
    return { status: 'ok' };
  }

  /** O que a filial envia sozinha (nota da venda, avisos do crediário), com o texto e os dias. */
  @Get(':branchId/notices')
  notices(@Param('branchId') branchId: string) {
    return this.one('SELECT app.whatsapp_notices($1) AS x', [requireUuid(branchId)]);
  }

  @Put(':branchId/notices/:kind')
  async saveNotice(@Param('branchId') branchId: string, @Param('kind') kind: string, @RequestBody() rawBody: unknown) {
    await this.one('SELECT app.whatsapp_notice_save($1, $2, $3::jsonb) AS x', [requireUuid(branchId), kind, JSON.stringify(asBody(rawBody))]);
    return { status: 'ok' };
  }

  /** Liga o número ou acompanha a leitura do QR Code (a tela repete a chamada enquanto espera). */
  @Post(':branchId/connect')
  @HttpCode(200)
  connect(@Param('branchId') branchId: string) {
    const id = requireUuid(branchId);
    if (!this.whatsapp.configured) throw new AppError('FA364');
    return this.whatsapp.connect(id);
  }

  @Post(':branchId/disconnect')
  @HttpCode(200)
  async disconnect(@Param('branchId') branchId: string) {
    const id = requireUuid(branchId);
    if (!this.whatsapp.configured) throw new AppError('FA364');
    await this.whatsapp.disconnect(id);
    return { status: 'ok' };
  }

  @Post(':branchId/resume')
  @HttpCode(200)
  async resume(@Param('branchId') branchId: string) {
    await this.one('SELECT app.whatsapp_resume($1) AS x', [requireUuid(branchId)]);
    return { status: 'ok' };
  }

  /** Envio de teste: entra na fila como qualquer mensagem e sai no ritmo da filial. */
  @Post(':branchId/messages')
  async send(@Param('branchId') branchId: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const id = await this.one<string>('SELECT app.whatsapp_enqueue($1, $2, $3, $4) AS x', [
      requireUuid(branchId), stringOrNull(body.phone, 'FA367'), stringOrNull(body.name, 'FA367'), stringOrNull(body.text, 'FA368'),
    ]);
    return { id };
  }
}

/** Avisos do serviço do WhatsApp: sem sessão, autenticados pelo cabeçalho que só o serviço conhece. */
@Controller('integrations/whatsapp')
export class WhatsappWebhookController {
  constructor(@Inject(WhatsappService) private readonly whatsapp: WhatsappService) {}

  @Post('webhook')
  @HttpCode(200)
  @Throttle({ default: { limit: 1200, ttl: 60_000 } })
  receive(@Headers(WEBHOOK_HEADER) token: unknown, @RequestBody() body: unknown) {
    return this.whatsapp.webhook(token, body);
  }
}
