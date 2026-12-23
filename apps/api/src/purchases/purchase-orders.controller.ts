import { codeFromDbError } from '@farmaerp/error-catalog';
import { Body, Controller, Get, HttpCode, Inject, Param, Post, Put, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const STATUSES = ['open', 'draft', 'sent', 'partial', 'received', 'closed', 'cancelled'];
const ACTIONS = ['send', 'reopen', 'close', 'cancel'];

/** Produtos do pedido como o banco espera: produto e quantidade na unidade do estoque. */
function parseItems(value: unknown): string {
  if (!Array.isArray(value) || value.length > 1000) throw new AppError('FA005');
  const items = value.map((entry) => {
    const item = asBody(entry);
    const quantity = item.quantity;
    if (typeof quantity !== 'number' || !Number.isFinite(quantity)) throw new AppError('FA005');
    return { productId: requireUuid(item.productId), quantity };
  });
  return JSON.stringify(items);
}

/**
 * Pedidos de compra da filial. O banco confere quem vê e quem grava, numera o pedido, guarda a
 * situação e dá baixa quando a nota de compra é lançada.
 */
@Controller('admin/purchase-orders')
@UseGuards(SessionGuard)
export class PurchaseOrdersController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  /** Pedidos da filial. `status`: "open" (em aberto), uma situação ou vazio (todos). */
  @Get()
  list(@Query('branch') branch: string | undefined, @Query('status') status: string | undefined, @Query('supplier') supplier: string | undefined) {
    const branchId = requireUuid(branch);
    if (status !== undefined && status !== '' && !STATUSES.includes(status)) throw new AppError('FA005');
    const supplierId = supplier === undefined || supplier === '' ? null : requireUuid(supplier);
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.purchase_orders($1, $2, $3) AS r', [branchId, status || null, supplierId])).rows[0].r,
    );
  }

  /** Um pedido: produtos, notas que deram baixa e histórico. */
  @Get(':id')
  detail(@Param('id') id: string) {
    const orderId = requireUuid(id);
    return this.database.withContext(
      async (client) => (await client.query<{ r: unknown }>('SELECT app.purchase_order_detail($1) AS r', [orderId])).rows[0].r,
    );
  }

  /** Grava um pedido novo, em rascunho. */
  @Post()
  create(@Body() raw: unknown) {
    const body = asBody(raw);
    const branchId = requireUuid(body.branchId);
    const supplierId = requireUuid(body.supplierId);
    const items = parseItems(body.items ?? []);
    return this.database.withContext(async (client) => ({
      id: (await client.query<{ id: string }>('SELECT app.create_purchase_order($1, $2, $3::jsonb) AS id', [branchId, supplierId, items])).rows[0].id,
    }));
  }

  /**
   * Grava de uma vez os pedidos de um fornecedor, um por filial: ou todos ou nenhum. Recusado, a
   * resposta diz em qual filial.
   */
  @Post('batch')
  createBatch(@Body() raw: unknown) {
    const body = asBody(raw);
    const supplierId = requireUuid(body.supplierId);
    if (!Array.isArray(body.orders) || body.orders.length === 0 || body.orders.length > 200) throw new AppError('FA005');
    const orders = body.orders
      .map((entry) => {
        const order = asBody(entry);
        return { branchId: requireUuid(order.branchId), items: parseItems(order.items) };
      })
      // Sempre na mesma ordem: a numeração trava por filial, e duas gravações juntas não se bloqueiam.
      .sort((left, right) => (left.branchId < right.branchId ? -1 : 1));
    if (new Set(orders.map((order) => order.branchId)).size !== orders.length || orders.some((order) => order.items === '[]')) {
      throw new AppError('FA005');
    }
    return this.database.withContext(async (client) => {
      const names = new Map(
        (await client.query<{ id: string; name: string }>('SELECT id, name FROM branch WHERE id = ANY ($1::uuid[])', [orders.map((order) => order.branchId)]))
          .rows.map((row) => [row.id, row.name]),
      );
      const created: { branchId: string; id: string }[] = [];
      for (const order of orders) {
        try {
          const { rows } = await client.query<{ id: string }>('SELECT app.create_purchase_order($1, $2, $3::jsonb) AS id', [order.branchId, supplierId, order.items]);
          created.push({ branchId: order.branchId, id: rows[0].id });
        } catch (error) {
          const code = codeFromDbError(error);
          const name = names.get(order.branchId);
          if (!code || !name) throw error;
          throw new AppError(code, { cause: error, detail: `Recusado na filial ${name}. Nenhum pedido foi gravado.` });
        }
      }
      return { orders: created };
    });
  }

  /** Troca os produtos do rascunho. */
  @Put(':id')
  async update(@Param('id') id: string, @Body() raw: unknown) {
    const orderId = requireUuid(id);
    const items = parseItems(asBody(raw).items);
    await this.database.withContext((client) => client.query('SELECT app.update_purchase_order($1, $2::jsonb)', [orderId, items]));
    return { ok: true };
  }

  /** Muda a situação: enviar, voltar para rascunho, encerrar ou cancelar. */
  /** Envia o pedido ao fornecedor pelo WhatsApp (resumo no texto e o pedido em PDF); o rascunho passa a enviado. */
  @Post(':id/whatsapp')
  @HttpCode(200)
  async whatsapp(@Param('id') id: string) {
    const orderId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.whatsapp_send_purchase_order($1)', [orderId]));
    return { status: 'queued' };
  }

  @Post(':id/:action')
  async act(@Param('id') id: string, @Param('action') action: string) {
    const orderId = requireUuid(id);
    if (!ACTIONS.includes(action)) throw new AppError('FA005');
    await this.database.withContext((client) => client.query('SELECT app.purchase_order_action($1, $2)', [orderId, action]));
    return { ok: true };
  }
}
