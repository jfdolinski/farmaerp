import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, Res, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import type { Response } from 'express';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;

function optionalDay(value?: string): string | null {
  if (value === undefined || value === '') return null;
  if (!DAY.test(value) || Number.isNaN(Date.parse(`${value}T00:00:00Z`))) throw new AppError('FA005');
  return value;
}

/** Situações da venda para o filtro da lista. */
const SITUATIONS = ['normal', 'partially_returned', 'returned', 'canceled'];

/** Situações da nota fiscal para o filtro; unauthorized junta pendente, rejeitada e contingência, sem as vendas canceladas. */
const FISCAL = ['pending', 'authorized', 'rejected', 'contingency', 'canceled', 'unauthorized'];

/** Vendas num pedido só de reenvio ao caixa (o banco confere de novo). */
const MAX_RESEND = 200;

/** Vendas que chegaram dos PDVs. Quem vê o quê é decidido no banco. */
@Controller('admin/sales')
@UseGuards(SessionGuard)
export class SalesController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get()
  list(
    @Query('branch') branch?: string,
    @Query('from') from?: string,
    @Query('to') to?: string,
    @Query('situacao') situation?: string,
    @Query('nota') fiscal?: string,
    @Query('cupom') print?: string,
  ) {
    // Situação: normal, devolvida em parte, devolvida ou cancelada (vazio: todas).
    if (situation !== undefined && situation !== '' && !SITUATIONS.includes(situation)) throw new AppError('FA005');
    if (fiscal !== undefined && fiscal !== '' && !FISCAL.includes(fiscal)) throw new AppError('FA005');
    // Comprovante: unconfirmed (parou na fila, falhou ou ficou sem confirmação) ou todos.
    if (print !== undefined && print !== '' && print !== 'unconfirmed') throw new AppError('FA005');
    const params = [branch ? requireUuid(branch) : null, optionalDay(from), optionalDay(to), situation || null, fiscal || null, print || null];
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM app.list_sales($1, $2, $3, $4, $5, $6)', params)).rows,
    );
  }

  @Get(':id')
  detail(@Param('id') id: string) {
    const saleId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ detail: Record<string, unknown> | null }>('SELECT app.sale_detail($1) AS detail', [saleId]);
      if (rows[0].detail === null) throw new AppError('FA006');
      // NFC-e da venda (sem o XML), quando o caixa já mandou.
      const fiscal = await client.query<{ d: unknown }>('SELECT app.sale_fiscal_document($1) AS d', [saleId]);
      // Envios da compra ao cliente por e-mail (endereço mascarado).
      const emails = await client.query<{ e: unknown }>('SELECT app.sale_emails($1) AS e', [saleId]);
      // Entrega pedida no caixa (vai para o Flow).
      const delivery = await client.query<{ d: unknown }>('SELECT app.sale_delivery_detail($1) AS d', [saleId]);
      // Por que a nota não saiu, quando o caixa mandou o motivo (código do catálogo e o detalhe técnico).
      const pending = await client.query<{ code: string | null; detail: string | null; at: string | null }>(
        'SELECT nfce_pending_code AS code, nfce_pending_detail AS detail, nfce_pending_at AS at FROM v_sale WHERE id = $1',
        [saleId],
      );
      const reason = pending.rows[0]?.code ? pending.rows[0] : null;
      // CPF ou CNPJ que o consumidor pediu na nota (mascarado).
      const invoice = await client.query<{ d: string | null }>('SELECT app.mask_document(invoice_document) AS d FROM v_sale WHERE id = $1', [saleId]);
      // Linha do tempo da venda (aba Auditoria).
      const audit = await client.query<{ a: unknown }>('SELECT app.sale_audit($1) AS a', [saleId]);
      // Pedido ao caixa para reenviar a nota: o último e se pode pedir de novo.
      const resend = await client.query<{ r: unknown }>('SELECT app.sale_nfce_resend($1) AS r', [saleId]);
      // Itens sem tributação para a nota, enquanto ela não saiu: o caixa só conta o primeiro que encontra.
      const taxProblems = await client.query<{ line: number; message: string | null }>('SELECT * FROM app.sale_tax_problems($1)', [saleId]);
      // Margem da venda (só vem para quem pode liberar venda abaixo da margem na filial).
      const margin = await client.query<{ m: unknown }>('SELECT app.sale_margin_detail($1) AS m', [saleId]);
      // Impressão dos comprovantes, do registro mais novo para o mais antigo.
      const prints = await client.query<{ p: unknown }>('SELECT app.sale_prints($1) AS p', [saleId]);
      return {
        ...rows[0].detail,
        prints: prints.rows[0]?.p ?? [],
        margin: margin.rows[0].m,
        nfce: fiscal.rows[0].d,
        email: emails.rows[0].e,
        delivery: delivery.rows[0].d,
        nfce_pending: reason,
        invoice_document: invoice.rows[0]?.d ?? null,
        audit: audit.rows[0].a ?? [],
        nfce_resend: resend.rows[0].r,
        tax_problems: taxProblems.rows,
      };
    });
  }

  /**
   * Vários pedidos ao caixa de uma vez, cada venda com o seu resultado: a que não pode volta com o código
   * do erro e não derruba as outras.
   */
  @Post('nfce-resend')
  @HttpCode(200)
  @Throttle({ default: { limit: 20, ttl: 60_000 } })
  requestNfceResendMany(@RequestBody() rawBody: unknown) {
    const { saleIds } = asBody(rawBody);
    if (!Array.isArray(saleIds) || saleIds.length === 0 || saleIds.length > MAX_RESEND) throw new AppError('FA005');
    const ids = saleIds.map((id) => requireUuid(id));
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ sale_id: string; sale_code: string | null; error_code: string | null }>(
        'SELECT sale_id, sale_code, error_code FROM app.request_nfce_resend_many($1::uuid[])', [ids],
      );
      return { results: rows };
    });
  }

  /**
   * Pede ao caixa da venda que reenvie (ou emita) a NFC-e; o pedido desce na próxima sincronização.
   * A plataforma dentro do cliente também pode pedir.
   */
  @Post(':id/nfce-resend')
  @HttpCode(201)
  @Throttle({ default: { limit: 20, ttl: 60_000 } })
  requestNfceResend(@Param('id') id: string) {
    const saleId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.request_nfce_resend($1) AS id', [saleId]);
      return { id: rows[0].id };
    });
  }

  /** Reenvia a compra ao cliente por e-mail (a rotina de e-mail manda no minuto seguinte). */
  @Post(':id/email')
  @HttpCode(200)
  @Throttle({ default: { limit: 20, ttl: 60_000 } })
  resendEmail(@Param('id') id: string) {
    const saleId = requireUuid(id);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.resend_sale_email($1) AS id', [saleId]);
      return { id: rows[0].id };
    });
  }

  /** XML da NFC-e da venda (autorizado com o protocolo, ou o assinado quando ficou pendente). */
  @Get(':id/nfce.xml')
  async nfceXml(@Param('id') id: string, @Res() response: Response) {
    const saleId = requireUuid(id);
    const file = await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ x: { access_key: string; xml: string } | null }>('SELECT app.sale_fiscal_xml($1) AS x', [saleId]);
      if (rows[0].x === null) throw new AppError('FA006');
      return rows[0].x;
    });
    response.status(200).type('application/xml; charset=utf-8').attachment(`NFCe-${file.access_key}.xml`).send(file.xml);
  }
}
