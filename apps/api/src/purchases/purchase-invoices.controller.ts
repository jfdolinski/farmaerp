import {
  Body as RequestBody,
  Controller,
  Get,
  HttpCode,
  Inject,
  Param,
  Post,
  Put,
  Query,
  UseGuards,
} from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { verifyPassword } from '../auth/password.js';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, paymentCode, Body, optionalText, requireText, requireUuid } from '../common/parse.js';
import { appEnvironment } from '../config/environment.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { readAuthorizedNfe, sha256 } from './nfe-xml.js';

/** Data aaaa-mm-dd que existe no calendário. */
const isIsoDate = (value: string) =>
  /^\d{4}-\d{2}-\d{2}$/.test(value) && new Date(`${value}T00:00:00Z`).toISOString().slice(0, 10) === value;

const STATUSES = new Set(['review', 'not_postable', 'posted', 'cancelled']);
const MAX_BATCHES = 50;

function optionalUuid(body: Body, field: string): string | null {
  const value = body[field];
  return value === undefined || value === null || value === '' ? null : requireUuid(value);
}

/** As notas de um grupo de conferência: o banco confere quantas são, o fornecedor e a filial. */
function groupInvoiceIds(body: Body): string[] {
  const value = body.invoiceIds;
  if (!Array.isArray(value) || value.length > 100) throw new AppError('FA589');
  return value.map((id: unknown) => requireUuid(id));
}

/** Lotes digitados: só confere o formato; o banco confere número, datas, quantidade e repetição. */
function batchList(body: Body): unknown[] {
  const value = body.batches;
  if (!Array.isArray(value) || value.length > MAX_BATCHES) throw new AppError('FA936');
  return value.map((entry: unknown) => {
    if (typeof entry !== 'object' || entry === null || Array.isArray(entry)) throw new AppError('FA936');
    const batch = entry as Body;
    const text = (field: string, max: number, required: boolean) => {
      const raw = batch[field];
      if (raw === undefined || raw === null || raw === '') {
        if (required) throw new AppError('FA936');
        return null;
      }
      if (typeof raw !== 'string' && typeof raw !== 'number') throw new AppError('FA936');
      const textValue = String(raw).trim();
      if (textValue.length > max) throw new AppError('FA936');
      return textValue;
    };
    return {
      number: text('number', 20, true),
      quantity: text('quantity', 20, true),
      expiresOn: text('expiresOn', 10, true),
      manufacturedOn: text('manufacturedOn', 10, false),
    };
  });
}

/** Itens da devolução: só confere o formato; o banco confere o resto. */
function returnItems(body: Body): unknown[] {
  const value = body.items;
  if (!Array.isArray(value) || value.length === 0 || value.length > 500) throw new AppError('FA005');
  return value.map((entry: unknown) => {
    if (typeof entry !== 'object' || entry === null || Array.isArray(entry)) throw new AppError('FA005');
    const item = entry as Body;
    if (typeof item.quantity !== 'number' || !Number.isFinite(item.quantity)) throw new AppError('FA005');
    return { itemId: requireUuid(item.itemId), quantity: item.quantity, batchId: optionalUuid(item, 'batchId') };
  });
}

/** Itens do novo fracionamento: [{ itemId, fraction }]; o banco confere o valor e a nota. */
function fractionItems(body: Body): { itemId: string; fraction: number }[] {
  const value = body.items;
  if (!Array.isArray(value) || value.length === 0 || value.length > 500) throw new AppError('FA005');
  return value.map((entry: unknown) => {
    if (typeof entry !== 'object' || entry === null || Array.isArray(entry)) throw new AppError('FA005');
    const item = entry as Body;
    if (typeof item.fraction !== 'number' || !Number.isFinite(item.fraction)) throw new AppError('FA005');
    return { itemId: requireUuid(item.itemId), fraction: item.fraction };
  });
}

function optionalBoolean(body: Body, field: string): boolean | null {
  const value = body[field];
  if (value === undefined || value === null) return null;
  if (typeof value !== 'boolean') throw new AppError('FA005');
  return value;
}

/** Notas de compra: importação e conferência. As regras e as permissões ficam no banco. */
@Controller('admin')
@UseGuards(SessionGuard)
export class PurchaseInvoicesController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
  ) {}

  /** Painel da entrada: cards, problemas e as notas com o cabeçalho completo (regras no banco). */
  @Get('purchase-entry-panel')
  panel(@Query('branch') branch?: string) {
    const branchId = branch ? requireUuid(branch) : null;
    return this.database.withContext(
      async (client) => (await client.query<{ p: unknown }>('SELECT app.purchase_entry_panel($1) AS p', [branchId])).rows[0].p,
    );
  }

  @Get('purchase-invoices')
  list(@Query('branch') branch?: string, @Query('status') status?: string) {
    const branchId = branch ? requireUuid(branch) : null;
    if (status !== undefined && status !== '' && !STATUSES.has(status)) {
      throw new AppError('FA005');
    }
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.list_purchase_invoices($1, $2)', [branchId, status || null]);
      return rows;
    });
  }

  /**
   * O XML chega como texto (application/xml). A assinatura, o protocolo e a chave são conferidos
   * aqui; quem decide filial, permissão e situação é o banco. O motivo de uma recusa vai só para o log.
   */
  @Post('purchase-invoices')
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  import(@RequestBody() raw: unknown) {
    if (typeof raw !== 'string' || raw.trim() === '') {
      throw new AppError('FA930');
    }
    const { detail, ...data } = readAuthorizedNfe(raw);
    const acceptsTest = appEnvironment() !== 'production';
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>(
        'SELECT app.import_purchase_invoice($1::jsonb, $2, $3, $4) AS id',
        [JSON.stringify(data), raw, sha256(raw), acceptsTest],
      );
      const id = rows[0].id;
      // Os dados completos e as duplicatas: se falhar, a nota fica importada e a rotina tenta depois.
      await client.query('SAVEPOINT content');
      try {
        await client.query('SELECT app.store_purchase_content($1, $2::jsonb, $3::jsonb)', [
          id, JSON.stringify(detail.content), JSON.stringify(detail.installments),
        ]);
        await client.query('RELEASE SAVEPOINT content');
      } catch (error) {
        await client.query('ROLLBACK TO SAVEPOINT content');
        this.logger.pino.warn({ context: 'PurchaseInvoices', invoiceId: id, err: error }, 'conteúdo da nota não gravado na importação');
      }
      return { id };
    });
  }

  @Get('purchase-invoices/:id')
  detail(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query(
        `SELECT i.id, i.branch_id, b.name AS branch_name, i.supplier_id,
                COALESCE(s.trade_name, s.legal_name, i.emitter_name) AS supplier_name, i.emitter_cnpj, i.emitter_name,
                i.access_key, i.series, i.number, i.issued_at, i.authorized_at, i.protocol_number, i.environment,
                i.operation_type, i.purpose, i.products_total, i.discount_total, i.freight_total, i.insurance_total,
                i.other_total, i.ipi_total, i.st_total, i.invoice_total, i.status, i.not_postable_reason, i.created_at,
                i.source, i.confirmation, i.confirmation_required, i.confirmed_at, i.confirmation_message, i.cancelled_at,
                i.cancel_reason, cu.name AS cancelled_by_name,
                u.name AS author, app.has_permission('purchases.manage', i.branch_id) AS can_manage,
                app.has_permission('purchases.post', i.branch_id) AS can_post,
                app.has_permission('purchases.cancel', i.branch_id) AS can_cancel,
                app.has_permission('purchases.delete', i.branch_id) AS can_delete,
                app.has_permission('fiscal.nfe_issue', i.branch_id) AS can_issue_nfe,
                app.has_permission('purchases.negative_stock', i.branch_id) AS can_negative_stock,
                app.has_permission('purchases.cost_override', i.branch_id) AS can_override_cost
           FROM v_purchase_invoice i
           JOIN v_branch b ON b.id = i.branch_id
           LEFT JOIN v_supplier s ON s.id = i.supplier_id
           LEFT JOIN v_user_account u ON u.id = i.updated_by
           LEFT JOIN v_user_account cu ON cu.id = i.cancelled_by
          WHERE i.id = $1`,
        [invoiceId],
      );
      if (rows.length === 0) {
        throw new AppError('FA006');
      }
      const items = await client.query<{ id: string; product_id: string | null }>('SELECT * FROM app.purchase_invoice_items($1)', [invoiceId]);
      // Tipo do produto ligado: consumo interno e brinde entram sem estoque.
      const linked = [...new Set(items.rows.map((item) => item.product_id).filter((id): id is string => id !== null))];
      const kinds = new Map(
        linked.length === 0
          ? []
          : (await client.query<{ id: string; kind: string }>('SELECT id, kind FROM v_product WHERE id = ANY($1::uuid[])', [linked])).rows
              .map((row) => [row.id, row.kind]),
      );
      const posting = await client.query<{ item_id: string }>('SELECT * FROM app.purchase_invoice_posting($1)', [invoiceId]);
      const byItem = new Map(posting.rows.map(({ item_id: itemId, ...rest }) => [itemId, rest]));
      const events = await client.query(
        `SELECT e.kind, e.reason, e.created_at, u.name AS user_name
           FROM v_purchase_invoice_event e
           LEFT JOIN v_user_account u ON u.id = e.user_id
          WHERE e.invoice_id = $1
          ORDER BY e.created_at, e.id`,
        [invoiceId],
      );
      // Conteúdo completo do XML, duplicatas e auditoria (lançada, estornada e as alterações).
      const extra = await client.query<{ x: Record<string, unknown> | null }>('SELECT app.purchase_invoice_extra($1) AS x', [invoiceId]);
      // Entrada confiável: o sinal da nota em conferência, ou o que falta.
      const trust = await client.query<{ x: Record<string, unknown> | null }>('SELECT app.purchase_invoice_trust($1) AS x', [invoiceId]);
      // Devolução ao fornecedor: saldo de cada item (e lote) e as devoluções feitas.
      const returns = await client.query<{ x: Record<string, unknown> | null }>('SELECT app.purchase_invoice_returns($1) AS x', [invoiceId]);
      // NF-e das devoluções (emitidas pela central).
      const returnNfes = await client.query<{ x: unknown[] }>('SELECT app.purchase_invoice_return_nfes($1) AS x', [invoiceId]);
      return {
        ...rows[0],
        items: items.rows.map((item) => ({
          ...item,
          product_kind: item.product_id ? (kinds.get(item.product_id) ?? null) : null,
          posting: byItem.get(item.id) ?? null,
        })),
        events: events.rows,
        content: extra.rows[0]?.x?.content ?? null,
        content_read_at: extra.rows[0]?.x?.content_read_at ?? null,
        content_error: extra.rows[0]?.x?.content_error ?? null,
        installments: extra.rows[0]?.x?.installments ?? [],
        audit: extra.rows[0]?.x?.audit ?? [],
        trust: trust.rows[0]?.x ?? null,
        returns: returns.rows[0]?.x ?? { can_return: false, items: [], returns: [] },
        return_nfes: returnNfes.rows[0]?.x ?? [],
      };
    });
  }

  /** Conferência cega (check-in): a situação e os itens a contar, sem a quantidade da nota. */
  @Get('purchase-invoices/:id/checkin')
  checkin(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    return this.database.withContext(
      async (client) => (await client.query<{ c: unknown }>('SELECT app.purchase_checkin($1) AS c', [invoiceId])).rows[0].c,
    );
  }

  /** A contagem de todos os itens, em unidades de estoque (o que entra). Devolve a situação e os itens que não bateram. */
  @Post('purchase-invoices/:id/checkin')
  @HttpCode(200)
  submitCheckin(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const counts = asBody(rawBody).counts;
    if (!Array.isArray(counts) || counts.length === 0 || counts.length > 990) throw new AppError('FA005');
    const parsed = counts.map((raw) => {
      const entry = asBody(raw);
      if (typeof entry.stockQuantity !== 'number' || !Number.isFinite(entry.stockQuantity)) throw new AppError('FA005');
      return { item_id: requireUuid(entry.itemId), stock_quantity: entry.stockQuantity };
    });
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.submit_purchase_checkin($1, $2::jsonb) AS r', [invoiceId, JSON.stringify(parsed)])).rows[0].r,
    );
  }

  /** Conferência pela quantidade da nota, sem contagem (permissão própria). */
  @Post('purchase-invoices/:id/checkin/by-invoice')
  @HttpCode(200)
  checkinByInvoice(@Param('id') id: string) {
    return this.checkinGroupCall('SELECT app.submit_purchase_checkin_by_invoice($1) AS r', [[requireUuid(id)]]);
  }

  /**
   * Sugestão da conferência (permissão de conferir pela nota): as quantidades da nota em unidades de
   * estoque, para a tela preencher os campos. Uma nota: por item; grupo: somadas por produto. Não grava.
   */
  @Post('purchase-checkin-suggestion')
  @HttpCode(200)
  checkinSuggestion(@RequestBody() rawBody: unknown) {
    return this.checkinGroupCall('SELECT app.purchase_checkin_suggestion($1) AS r', [groupInvoiceIds(asBody(rawBody))]);
  }

  /** Finalizar depois da sugestão: grava o que o usuário revisou (item numa nota, produto no grupo). */
  @Post('purchase-checkin-suggested')
  @HttpCode(200)
  submitSuggestedCheckin(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const invoiceIds = groupInvoiceIds(body);
    const key = new Set(invoiceIds).size === 1 ? 'item_id' : 'product_id';
    const counts = body.counts;
    if (!Array.isArray(counts) || counts.length === 0 || counts.length > 5000) throw new AppError('FA005');
    const parsed = counts.map((raw) => {
      const entry = asBody(raw);
      if (typeof entry.stockQuantity !== 'number' || !Number.isFinite(entry.stockQuantity)) throw new AppError('FA005');
      return { [key]: requireUuid(entry.id), stock_quantity: entry.stockQuantity };
    });
    return this.checkinGroupCall('SELECT app.submit_purchase_checkin_suggested($1, $2::jsonb) AS r', [invoiceIds, JSON.stringify(parsed)]);
  }

  /** Conferência em grupo: as notas (mesmo fornecedor e filial) e os produtos somados, sem a quantidade das notas. */
  @Post('purchase-checkin-groups/view')
  @HttpCode(200)
  checkinGroup(@RequestBody() rawBody: unknown) {
    return this.checkinGroupCall('SELECT app.purchase_checkin_group($1) AS r', [groupInvoiceIds(asBody(rawBody))]);
  }

  /** Compara o contado de um produto com a soma das notas do grupo: under, match ou over. */
  @Post('purchase-checkin-groups/compare')
  @HttpCode(200)
  compareCheckinGroup(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (typeof body.stockQuantity !== 'number' || !Number.isFinite(body.stockQuantity)) throw new AppError('FA629');
    return this.checkinGroupCall('SELECT app.purchase_checkin_group_compare($1, $2, $3) AS r', [
      groupInvoiceIds(body), requireUuid(body.productId), body.stockQuantity,
    ]);
  }

  /** A contagem do grupo, por produto, em unidades de estoque; o banco reparte entre as notas. */
  @Post('purchase-checkin-groups/submit')
  @HttpCode(200)
  submitCheckinGroup(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const counts = body.counts;
    if (!Array.isArray(counts) || counts.length === 0 || counts.length > 5000) throw new AppError('FA005');
    const parsed = counts.map((raw) => {
      const entry = asBody(raw);
      if (typeof entry.stockQuantity !== 'number' || !Number.isFinite(entry.stockQuantity)) throw new AppError('FA005');
      return { product_id: requireUuid(entry.productId), stock_quantity: entry.stockQuantity };
    });
    return this.checkinGroupCall('SELECT app.submit_purchase_checkin_group($1, $2::jsonb) AS r', [groupInvoiceIds(body), JSON.stringify(parsed)]);
  }

  /** O grupo conferido pela quantidade das notas, sem contagem. */
  @Post('purchase-checkin-groups/by-invoice')
  @HttpCode(200)
  checkinGroupByInvoice(@RequestBody() rawBody: unknown) {
    return this.checkinGroupCall('SELECT app.submit_purchase_checkin_by_invoice($1) AS r', [groupInvoiceIds(asBody(rawBody))]);
  }

  private checkinGroupCall(sql: string, params: unknown[]) {
    return this.database.withContext(async (client) => (await client.query<{ r: unknown }>(sql, params)).rows[0].r);
  }

  /** Aceita a divergência: entra o contado e a falta vira devolução pendente. */
  @Post('purchase-invoices/:id/checkin/accept')
  @HttpCode(200)
  async acceptCheckin(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const reason = optionalText(asBody(rawBody), 'reason', 500);
    await this.database.withContext((client) => client.query('SELECT app.accept_purchase_checkin($1, $2)', [invoiceId, reason]));
    return { status: 'accepted' };
  }

  @Post('purchase-invoices/:id/discard')
  @HttpCode(200)
  async discard(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const reason = optionalText(asBody(rawBody), 'reason', 500);
    await this.database.withContext((client) =>
      client.query('SELECT app.discard_purchase_invoice($1, $2)', [invoiceId, reason]),
    );
    return { status: 'ok' };
  }

  /** Operação (cadastro de operações) de cada item da nota e o que ela faz no lançamento. */
  @Get('purchase-invoices/:id/operations')
  operations(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    return this.database.withContext(
      async (client) =>
        (await client.query<{ o: unknown }>('SELECT app.purchase_invoice_operations($1) AS o', [invoiceId])).rows[0].o,
    );
  }

  /** Escolhe à mão a operação de um item; sem operationId, volta para a do cadastro pelo CFOP. */
  @Put('purchase-invoice-items/:id/operation')
  @HttpCode(200)
  async setItemOperation(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const itemId = requireUuid(id);
    const raw = asBody(rawBody).operationId;
    const operationId = raw === undefined || raw === null || raw === '' ? null : requireUuid(raw);
    await this.database.withContext((client) =>
      client.query('SELECT app.set_purchase_item_operation($1, $2)', [itemId, operationId]),
    );
    return { status: 'ok' };
  }

  /** Contas a pagar da nota: a sugestão (do XML ou do valor da nota), a fonte e o que foi confirmado. */
  @Get('purchase-invoices/:id/payable')
  payable(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    return this.database.withContext(
      async (client) => (await client.query<{ p: unknown }>('SELECT app.purchase_payable($1) AS p', [invoiceId])).rows[0].p,
    );
  }

  /** Prévia do rateio para um total dos títulos (?total=56.10). */
  @Get('purchase-invoices/:id/payable/preview')
  payablePreview(@Param('id') id: string, @Query('total') total?: string) {
    const invoiceId = requireUuid(id);
    if (!total || !/^\d{1,13}(\.\d{1,2})?$/.test(total)) throw new AppError('FA633');
    return this.database.withContext(
      async (client) =>
        (await client.query<{ p: unknown }>('SELECT app.purchase_payable_preview($1, $2::numeric) AS p', [invoiceId, total])).rows[0].p,
    );
  }

  /** Confirma os títulos (sem títulos: a sugestão como está), rateia a diferença no custo e lança a nota. */
  @Post('purchase-invoices/:id/payable')
  @HttpCode(200)
  confirmPayable(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const raw = asBody(rawBody).titles;
    let titles: unknown[] | null = null;
    if (raw !== undefined && raw !== null) {
      if (!Array.isArray(raw)) throw new AppError('FA633');
      titles = raw.map((entry) => {
        const title = asBody(entry);
        // Desconto, acréscimo e taxa de boleto só vão quando informados: sem eles, o título segue igual à sugestão.
        const adjustments = Object.fromEntries(
          ([['discount', title.discount], ['surcharge', title.surcharge], ['bank_fee', title.bankFee]] as const).filter(
            ([, value]) => value !== undefined && value !== null && value !== '' && value !== 0,
          ),
        );
        const barcode = paymentCode(title.barcode);
        if (barcode !== null) adjustments.barcode = barcode;
        return { number: title.number ?? null, due_date: title.dueDate ?? null, amount: title.amount ?? null, ...adjustments };
      });
    }
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.confirm_purchase_payable($1, $2::jsonb) AS r', [
          invoiceId,
          titles === null ? null : JSON.stringify(titles),
        ])).rows[0].r,
    );
  }

  /** Atualização de preços da nota lançada: os produtos que mudaram de custo, com a sugestão e a família. */
  @Get('purchase-invoices/:id/prices')
  prices(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    return this.database.withContext(
      async (client) => (await client.query<{ p: unknown }>('SELECT app.purchase_price_update($1) AS p', [invoiceId])).rows[0].p,
    );
  }

  /**
   * Aplica (ou agenda, com scheduleFor aaaa-mm-dd) só os preços enviados ([{productId, price, margin?, family,
   * closeExceptions}]); os outros produtos da nota continuam pendentes.
   */
  @Post('purchase-invoices/:id/prices')
  @HttpCode(200)
  async applyPrices(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const body = asBody(rawBody);
    const raw = body.items;
    if (!Array.isArray(raw) || raw.length > 990) throw new AppError('FA637');
    const schedule = body.scheduleFor === undefined || body.scheduleFor === null || body.scheduleFor === '' ? null : body.scheduleFor;
    if (schedule !== null && (typeof schedule !== 'string' || !isIsoDate(schedule))) throw new AppError('FA637');
    const items = raw.map((entry) => {
      const item = asBody(entry);
      return {
        product_id: requireUuid(item.productId), price: item.price ?? null, margin: item.margin ?? null, family: item.family === true,
        // Encerrar os preços específicos de filial do produto (e da família): decisão de quem aplica.
        close_exceptions: item.closeExceptions === true,
      };
    });
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: { applied: number; scheduled: number } }>('SELECT app.apply_purchase_prices($1, $2::jsonb, $3::date) AS r', [
          invoiceId,
          JSON.stringify(items),
          schedule,
        ])).rows[0].r,
    );
  }

  /** Descarta produtos da atualização de preços da nota: saem das pendências sem mudar preço. */
  @Post('purchase-invoices/:id/prices/discard')
  @HttpCode(200)
  async discardPrices(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const raw = asBody(rawBody).productIds;
    if (!Array.isArray(raw) || raw.length === 0 || raw.length > 990) throw new AppError('FA637');
    const productIds = raw.map((value: unknown) => requireUuid(value));
    const discarded = await this.database.withContext(
      async (client) =>
        (await client.query<{ n: number }>('SELECT app.discard_purchase_prices($1, $2::uuid[]) AS n', [invoiceId, productIds])).rows[0].n,
    );
    return { discarded };
  }

  /** Cancela o agendamento de um produto da nota: ele volta a ficar pendente. */
  @Post('purchase-invoices/:id/prices/:productId/cancel-schedule')
  @HttpCode(200)
  async cancelPriceSchedule(@Param('id') id: string, @Param('productId') productId: string) {
    const invoiceId = requireUuid(id);
    const product = requireUuid(productId);
    await this.database.withContext((client) => client.query('SELECT app.cancel_purchase_price_schedule($1, $2)', [invoiceId, product]));
    return { cancelled: true };
  }

  /** Preços pendentes de todas as notas lançadas (de cada produto, a nota mais recente). */
  @Get('purchase-prices/pending')
  pendingPrices() {
    return this.database.withContext(
      async (client) => (await client.query<{ p: unknown }>('SELECT app.pending_purchase_prices() AS p')).rows[0].p,
    );
  }

  @Post('purchase-invoices/:id/post')
  @HttpCode(200)
  async post(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    await this.database.withContext((client) =>
      client.query('SELECT app.post_purchase_invoice($1)', [invoiceId]),
    );
    return { status: 'ok' };
  }

  @Post('purchase-invoices/:id/reverse')
  @HttpCode(200)
  async reverse(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const reason = optionalText(asBody(rawBody), 'reason', 500);
    await this.database.withContext((client) =>
      client.query('SELECT app.reverse_purchase_invoice($1, $2)', [invoiceId, reason]),
    );
    return { status: 'ok' };
  }

  /** Cancela a nota: lançada, sai do estoque; fica guardada como cancelada. */
  /** Devolve itens da nota lançada ao fornecedor (espelho da nota). O banco confere saldo, lote e estoque. */
  @Post('purchase-invoices/:id/returns')
  async returnItems(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const body = asBody(rawBody);
    const items = returnItems(body);
    const reason = optionalText(body, 'reason', 500);
    const { rows } = await this.database.withContext((client) =>
      client.query<{ id: string }>('SELECT app.return_purchase_items($1, $2::jsonb, $3) AS id', [invoiceId, JSON.stringify(items), reason]),
    );
    return { id: rows[0].id };
  }

  @Post('purchase-invoices/:id/cancel')
  @HttpCode(200)
  async cancel(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const reason = optionalText(asBody(rawBody), 'reason', 500);
    await this.database.withContext((client) =>
      client.query('SELECT app.cancel_purchase_invoice($1, $2)', [invoiceId, reason]),
    );
    return { status: 'ok' };
  }

  /** Prévia da exclusão da entrada: títulos que saem, títulos com baixa que ficam e se pode excluir. */
  @Get('purchase-invoices/:id/delete-preview')
  deletePreview(@Param('id') id: string) {
    const invoiceId = requireUuid(id);
    return this.database.withContext(
      async (client) => (await client.query<{ p: unknown }>('SELECT app.purchase_entry_delete_preview($1) AS p', [invoiceId])).rows[0].p,
    );
  }

  /**
   * Exclui a entrada da nota lançada (manutenção de notas): desfaz estoque e custo, mantém os preços,
   * exclui os títulos sem baixa e mantém os com baixa para quando a nota voltar. Motivo obrigatório.
   */
  @Post('purchase-invoices/:id/delete')
  @HttpCode(200)
  async deleteEntry(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const reason = optionalText(asBody(rawBody), 'reason', 500);
    const { rows } = await this.database.withContext((client) =>
      client.query<{ r: { removed_titles: number; kept_titles: number } }>('SELECT app.delete_purchase_entry($1, $2) AS r', [invoiceId, reason]),
    );
    return rows[0].r;
  }

  /** Novo fracionamento de um item da nota lançada: o banco acerta estoque, custo e vínculo. */
  @Post('purchase-invoice-items/:id/fraction')
  @HttpCode(200)
  async changeFraction(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const itemId = requireUuid(id);
    const body = asBody(rawBody);
    const fraction = body.fraction;
    if (typeof fraction !== 'number' || !Number.isFinite(fraction)) throw new AppError('FA005');
    const reason = optionalText(body, 'reason', 500);
    await this.database.withContext((client) =>
      client.query('SELECT app.change_purchase_item_fraction($1, $2, $3)', [itemId, fraction, reason]),
    );
    return { status: 'ok' };
  }

  /** Manutenção de notas: o fracionamento de vários itens da nota lançada de uma vez (tudo ou nada, no banco). */
  @Post('purchase-invoices/:id/fractions')
  @HttpCode(200)
  async changeFractions(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const invoiceId = requireUuid(id);
    const body = asBody(rawBody);
    const items = fractionItems(body);
    const reason = optionalText(body, 'reason', 500);
    const { rows } = await this.database.withContext((client) =>
      client.query<{ changed: number }>('SELECT app.change_purchase_item_fractions($1, $2::jsonb, $3) AS changed', [
        invoiceId,
        JSON.stringify(items),
        reason,
      ]),
    );
    return { changed: rows[0].changed };
  }

  /** Notas lançadas para a manutenção: filtros de filial, período (emissão), fornecedor e número. */
  @Get('purchase-maintenance')
  maintenanceList(
    @Query('branch') branch?: string,
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('supplier') supplier?: string,
    @Query('number') number?: string,
  ) {
    const branchId = branch ? requireUuid(branch) : null;
    const day = (value?: string) => {
      if (value === undefined || value === '') return null;
      if (!/^\d{4}-\d{2}-\d{2}$/.test(value) || Number.isNaN(Date.parse(`${value}T00:00:00Z`))) throw new AppError('FA005');
      return value;
    };
    const fromDay = day(from);
    const toDay = day(to);
    if (number !== undefined && number !== '' && !/^\d{1,9}$/.test(number)) throw new AppError('FA005');
    const supplierText = supplier?.trim().slice(0, 100) || null;
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.list_posted_purchase_invoices($1, $2, $3, $4, $5)', [
        branchId,
        fromDay,
        toDay,
        supplierText,
        number ? Number(number) : null,
      ]);
      return rows;
    });
  }

  @Post('purchase-invoice-items/:id/batches')
  @HttpCode(200)
  async setBatches(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const itemId = requireUuid(id);
    const batches = batchList(asBody(rawBody));
    await this.database.withContext((client) =>
      client.query('SELECT app.set_purchase_item_batches($1, $2::jsonb)', [itemId, JSON.stringify(batches)]),
    );
    return { status: 'ok' };
  }

  /** O banco confere a permissão e a trava; a senha só a API consegue conferir, porque o Argon2 fica aqui. */
  /** Fracionamento do item na conferência (nota ainda não lançada): grava no vínculo do código do fornecedor. */
  @Post('purchase-invoice-items/:id/checkin-fraction')
  @HttpCode(200)
  async setFraction(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const itemId = requireUuid(id);
    const fraction = asBody(rawBody).fraction;
    if (typeof fraction !== 'number' || !Number.isFinite(fraction)) throw new AppError('FA668');
    await this.database.withContext((client) => client.query('SELECT app.set_purchase_item_fraction($1, $2)', [itemId, fraction]));
    return { status: 'ok' };
  }

  /** Compara o contado do item com a nota sem revelar a quantidade: under, match (com os lotes) ou over. */
  @Post('purchase-invoice-items/:id/checkin-compare')
  @HttpCode(200)
  compareCheckin(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const itemId = requireUuid(id);
    const quantity = asBody(rawBody).stockQuantity;
    if (typeof quantity !== 'number' || !Number.isFinite(quantity)) throw new AppError('FA629');
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.purchase_checkin_compare($1, $2) AS r', [itemId, quantity])).rows[0].r,
    );
  }

  @Post('purchase-invoice-items/:id/release-cost')
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  async releaseCost(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const itemId = requireUuid(id);
    const reason = optionalText(body, 'reason', 500);
    const password = requireText(body, 'password', 200);
    await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ hash: string | null }>('SELECT app.current_password_hash() AS hash');
      const currentHash = rows[0].hash;
      if (!currentHash || !(await verifyPassword(currentHash, password))) {
        throw new AppError('FA409');
      }
      await client.query('SELECT app.release_purchase_item_cost($1, $2)', [itemId, reason]);
    });
    return { status: 'ok' };
  }

  @Get('products/:id/average-costs')
  averageCosts(@Param('id') id: string) {
    const productId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.product_average_costs($1)', [productId]);
      return rows;
    });
  }

  @Post('purchase-invoice-items/:id/link')
  @HttpCode(200)
  link(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const itemId = requireUuid(id);
    const productId = requireUuid(asBody(rawBody).productId);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ result: unknown }>(
        'SELECT app.link_purchase_item($1, $2) AS result',
        [itemId, productId],
      );
      return rows[0].result;
    });
  }

  @Post('purchase-invoice-items/:id/duplicate')
  duplicate(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const itemId = requireUuid(id);
    const body = asBody(rawBody);
    const sourceId = requireUuid(body.sourceProductId);
    const data = {
      displayName: optionalText(body, 'displayName', 150),
      barcode: optionalText(body, 'barcode', 30),
      barcodeIsInternal: optionalBoolean(body, 'barcodeIsInternal'),
    };
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>(
        'SELECT app.duplicate_product_for_item($1, $2, $3::jsonb) AS id',
        [itemId, sourceId, JSON.stringify(data)],
      );
      return { id: rows[0].id };
    });
  }

  @Post('purchase-invoice-items/:id/catalog')
  fromCatalog(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const itemId = requireUuid(id);
    const body = asBody(rawBody);
    const data = {
      catalogProductId: requireUuid(body.catalogProductId),
      displayName: requireText(body, 'displayName', 150),
      barcode: optionalText(body, 'barcode', 30),
      barcodeIsInternal: optionalBoolean(body, 'barcodeIsInternal'),
      categoryId: optionalUuid(body, 'categoryId'),
    };
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>(
        'SELECT app.create_product_for_item($1, $2::jsonb) AS id',
        [itemId, JSON.stringify(data)],
      );
      return { id: rows[0].id };
    });
  }
}
