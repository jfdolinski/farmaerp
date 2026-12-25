import {
  Body as RequestBody,
  Controller,
  Get,
  Inject,
  Param,
  Post,
  Put,
  Query,
  UseGuards,
} from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const TEXT_FIELDS = ['name', 'kind', 'card_brand'] as const;
const PIX_FIELDS = ['branch_id', 'pix_key', 'pix_name', 'pix_city'] as const;
const NUMBER_FIELDS = ['fee_percent', 'settlement_days', 'position'] as const;
const RECEIPT_PRINT = ['automatic', 'ask', 'none'];
const BOOLEAN_FIELDS = ['asks_authorization', 'active', 'auto_print_check_coupon', 'in_cash_closing'] as const;

/** Só os campos conhecidos, com tamanho e tipo conferidos. As regras ficam no banco (FA016 a FA019). */
export function paymentFormData(rawBody: unknown): Record<string, unknown> {
  const body = asBody(rawBody);
  const data: Record<string, unknown> = {};
  for (const field of TEXT_FIELDS) {
    const value = body[field];
    if (value === undefined || value === null) continue;
    if (typeof value !== 'string' || value.length > 100) throw new AppError('FA017');
    data[field] = value;
  }
  for (const field of NUMBER_FIELDS) {
    const value = body[field];
    if (value === undefined || value === null) continue;
    if (typeof value !== 'number' || !Number.isFinite(value)) throw new AppError('FA017');
    data[field] = value;
  }
  for (const field of BOOLEAN_FIELDS) {
    const value = body[field];
    if (value === undefined) continue;
    if (typeof value !== 'boolean') throw new AppError('FA017');
    data[field] = value;
  }
  // Impressão do cupom ao finalizar a venda: automática, perguntar ou não imprimir.
  const receiptPrint = body.receipt_print;
  if (receiptPrint !== undefined) {
    if (typeof receiptPrint !== 'string' || !RECEIPT_PRINT.includes(receiptPrint)) throw new AppError('FA017');
    data.receipt_print = receiptPrint;
  }
  // Contas Pix por filial: lista curta, só texto (ou nulo). O banco limpa e confere.
  const pix = body.pix;
  if (pix !== undefined && pix !== null) {
    if (!Array.isArray(pix) || pix.length > 200) throw new AppError('FA017');
    data.pix = pix.map((raw: unknown) => {
      if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) throw new AppError('FA017');
      const account: Record<string, string | null> = {};
      for (const field of PIX_FIELDS) {
        const value = (raw as Record<string, unknown>)[field];
        if (value === undefined || value === null || value === '') {
          account[field] = null;
          continue;
        }
        if (typeof value !== 'string' || value.length > 100) throw new AppError('FA017');
        account[field] = value;
      }
      return account;
    });
  }
  return data;
}

/** Formas de pagamento do grupo: cadastro, lista e histórico. */
@Controller('admin/payment-forms')
@UseGuards(SessionGuard)
export class PaymentFormsController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get()
  list(@Query('inativas') inactive?: string) {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.list_payment_forms($1)', [inactive === '1']);
      return rows;
    });
  }

  @Get(':id/history')
  history(@Param('id') id: string) {
    const formId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.payment_form_history($1)', [formId]);
      return rows;
    });
  }

  @Post()
  create(@RequestBody() rawBody: unknown) {
    const data = paymentFormData(rawBody);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.save_payment_form(NULL, $1::jsonb) AS id', [
        JSON.stringify(data),
      ]);
      return { id: rows[0].id };
    });
  }

  @Put(':id')
  update(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const formId = requireUuid(id);
    const data = paymentFormData(rawBody);
    return this.database.withContext(async (client) => {
      await client.query('SELECT app.save_payment_form($1, $2::jsonb)', [formId, JSON.stringify(data)]);
      return { id: formId };
    });
  }
}
