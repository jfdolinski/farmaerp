import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Put, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const text = (value: unknown, max: number): string => {
  if (value === null || value === undefined) return '';
  if (typeof value !== 'string' || value.length > max) throw new AppError('FA005');
  return value;
};

/** Contador da empresa e envio dos XML a ele (Fiscal › Contador). As regras e a permissão ficam no banco. */
@Controller('admin/fiscal/accountants')
@UseGuards(SessionGuard)
export class AccountantController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private query<T>(sql: string, params: unknown[] = []): Promise<T> {
    return this.database.withContext(async (client) => (await client.query<{ x: T }>(sql, params)).rows[0].x);
  }

  /** Empresas com o contador, as filiais que podem enviar e os últimos envios. */
  @Get()
  list() {
    return this.query('SELECT app.accountant_list() AS x');
  }

  /** Grava o contador da empresa. */
  @Put(':companyId')
  async save(@Param('companyId') companyId: string, @RequestBody() raw: unknown) {
    const body = asBody(raw);
    const { emails, kinds } = body;
    if (!Array.isArray(emails) || emails.length > 20 || emails.some((email) => typeof email !== 'string' || email.length > 300)
      || !Array.isArray(kinds) || kinds.length > 6 || kinds.some((kind) => typeof kind !== 'string' || kind.length > 20)
      || typeof body.autoSend !== 'boolean' || !Number.isInteger(body.sendDay)) {
      throw new AppError('FA005');
    }
    const sender = body.senderBranchId === null || body.senderBranchId === undefined || body.senderBranchId === '' ? null : requireUuid(body.senderBranchId);
    const data = {
      name: text(body.name, 200), document: text(body.document, 30), crc: text(body.crc, 60), phone: text(body.phone, 30),
      emails, kinds, auto_send: body.autoSend, send_day: String(body.sendDay), sender_branch_id: sender,
    };
    await this.query('SELECT app.accountant_save($1, $2::jsonb) AS x', [requireUuid(companyId), JSON.stringify(data)]);
    return { saved: true };
  }

  /** "Enviar agora": manda (ou manda de novo) os XML de um mês. */
  @Post(':companyId/dispatches')
  @HttpCode(201)
  async send(@Param('companyId') companyId: string, @RequestBody() raw: unknown) {
    const { month } = asBody(raw);
    if (typeof month !== 'string' || !/^\d{4}-(0[1-9]|1[0-2])$/.test(month)) throw new AppError('FA005');
    const id = await this.query<string>('SELECT app.accountant_send_now($1, $2) AS x', [requireUuid(companyId), `${month}-01`]);
    return { id };
  }
}
