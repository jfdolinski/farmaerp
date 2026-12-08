import { Body, Controller, Get, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, optionalText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const KINDS = ['note', 'customer_order'];
const STATUSES = ['pending', 'open', 'ordered', 'arrived', 'delivered', 'dismissed'];

/**
 * Anotações de compra (produto que a loja percebeu que precisa ter) e encomendas de cliente. O banco
 * confere quem lança e quem vê, e muda a situação sozinho quando o pedido de compra é enviado e
 * quando a nota é lançada.
 */
@Controller('admin/purchase-requests')
@UseGuards(SessionGuard)
export class PurchaseRequestsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  /** Lançamentos da filial. `status`: "pending" (o que ainda pede ação), uma situação ou vazio. */
  @Get()
  list(@Query('branch') branch: string | undefined, @Query('kind') kind: string | undefined, @Query('status') status: string | undefined) {
    const branchId = requireUuid(branch);
    if (kind !== undefined && kind !== '' && !KINDS.includes(kind)) throw new AppError('FA005');
    if (status !== undefined && status !== '' && !STATUSES.includes(status)) throw new AppError('FA005');
    return this.database.withContext(
      async (client) =>
        (await client.query<{ r: unknown }>('SELECT app.purchase_requests($1, $2, $3) AS r', [branchId, kind || null, status || null])).rows[0].r,
    );
  }

  /** Clientes para a encomenda, pelo nome, código ou documento (ao menos 3 caracteres). Só nome e documento mascarado. */
  @Get('customers')
  customers(@Query('branch') branch: string | undefined, @Query('q') query: string | undefined) {
    const branchId = requireUuid(branch);
    if (typeof query !== 'string' || query.length > 100) throw new AppError('FA005');
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.search_request_customers($1, $2)', [branchId, query])).rows,
    );
  }

  /** Lança uma anotação (`kind` "note") ou uma encomenda ("customer_order", com cliente e quantidade). */
  @Post()
  create(@Body() raw: unknown) {
    const body = asBody(raw);
    const branchId = requireUuid(body.branchId);
    const productId = requireUuid(body.productId);
    if (typeof body.kind !== 'string' || !KINDS.includes(body.kind)) throw new AppError('FA005');
    const kind = body.kind;
    const customerId = body.customerId === undefined || body.customerId === null ? null : requireUuid(body.customerId);
    const quantity = body.quantity === undefined || body.quantity === null ? null : body.quantity;
    if (quantity !== null && (typeof quantity !== 'number' || !Number.isFinite(quantity))) throw new AppError('FA005');
    const note = optionalText(body, 'note', 300);
    return this.database.withContext(async (client) => ({
      id: (await client.query<{ id: string }>('SELECT app.create_purchase_request($1, $2, $3, $4, $5, $6) AS id', [
        branchId, kind, productId, quantity, customerId, note,
      ])).rows[0].id,
    }));
  }

  /** A encomenda foi entregue ao cliente. */
  @Post(':id/deliver')
  async deliver(@Param('id') id: string) {
    const requestId = requireUuid(id);
    await this.database.withContext((client) => client.query("SELECT app.purchase_request_action($1, 'deliver')", [requestId]));
    return { ok: true };
  }

  /** Dispensa a anotação ou a encomenda, com motivo. */
  @Post(':id/dismiss')
  async dismiss(@Param('id') id: string, @Body() raw: unknown) {
    const requestId = requireUuid(id);
    const reason = optionalText(asBody(raw), 'reason', 300);
    await this.database.withContext((client) => client.query("SELECT app.purchase_request_action($1, 'dismiss', $2)", [requestId, reason]));
    return { ok: true };
  }
}
