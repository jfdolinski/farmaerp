import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { verifyPassword } from '../auth/password.js';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, optionalText, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { deviceKeyHash } from '../staff/staff-app.controller.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from '../terminals/terminal.guard.js';

/**
 * Liberação à distância, lado do caixa (só com internet): pedir, consultar enquanto espera, usar a
 * liberação aprovada e desistir. Prazo, uso único e quem pode responder ficam no banco.
 */
@Controller('terminals/release-requests')
@UseGuards(TerminalGuard)
export class TerminalReleaseRequestsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private run(sql: string, params: unknown[]) {
    return this.database.withContext(async (client) => (await client.query<{ result: unknown }>(sql, params)).rows[0].result);
  }

  @Post()
  @HttpCode(200)
  create(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const value = body.value;
    if (value !== undefined && value !== null && (typeof value !== 'number' || !Number.isFinite(value))) throw new AppError('FA005');
    const data = {
      id: body.id === undefined || body.id === null ? null : requireUuid(body.id),
      operatorId: requireUuid(body.operatorId),
      permission: requireText(body, 'permission', 60),
      limitType: optionalText(body, 'limitType', 40),
      value: value ?? null,
      description: requireText(body, 'description', 200),
    };
    return this.run('SELECT app.pdv_release_request($1::jsonb) AS result', [JSON.stringify(data)]);
  }

  @Get(':id')
  status(@Param('id') id: string) {
    return this.run('SELECT app.pdv_release_request_status($1) AS result', [requireUuid(id)]);
  }

  @Post(':id/consume')
  @HttpCode(200)
  consume(@Param('id') id: string) {
    return this.run('SELECT app.pdv_release_request_consume($1) AS result', [requireUuid(id)]);
  }

  @Post(':id/cancel')
  @HttpCode(200)
  async cancel(@Param('id') id: string) {
    const requestId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.pdv_release_request_cancel($1)', [requestId]));
    return { status: 'canceled' };
  }
}

/**
 * Liberação à distância, lado de quem libera (retaguarda e app): os pedidos pendentes
 * que a pessoa pode responder e os últimos respondidos; aprovar ou recusar confirmando a senha
 * ou, no app, a chave do aparelho autorizado.
 */
@Controller('admin/release-requests')
@UseGuards(SessionGuard)
export class ReleaseRequestsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list() {
    return this.database.withContext(async (client) =>
      (await client.query<{ result: unknown }>('SELECT app.release_requests() AS result')).rows[0].result,
    );
  }

  @Post(':id/answer')
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  async answer(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const requestId = requireUuid(id);
    const body = asBody(rawBody);
    if (typeof body.approve !== 'boolean') throw new AppError('FA005');
    const reason = optionalText(body, 'reason', 500);
    // Quem responde confirma que é ele mesmo: a sessão aberta num computador não basta para liberar.
    // Na retaguarda, com a senha; no app, com a chave do aparelho autorizado (o celular confere a
    // digital ou o rosto antes de mandar).
    if (body.deviceId !== undefined && body.deviceId !== null) {
      const deviceId = requireUuid(body.deviceId);
      const keyHash = deviceKeyHash(body.deviceKey);
      return this.database.withContext(async (client) => {
        await client.query('SELECT app.confirm_staff_device($1, $2)', [deviceId, keyHash]);
        return (await client.query<{ result: unknown }>('SELECT app.answer_release_request($1, $2, $3) AS result', [requestId, body.approve, reason ?? null]))
          .rows[0].result;
      });
    }
    const password = requireText(body, 'password', 200);
    const hash = await this.database.withContext(async (client) =>
      (await client.query<{ hash: string | null }>('SELECT app.current_password_hash() AS hash')).rows[0].hash,
    );
    if (!hash || !(await verifyPassword(hash, password))) throw new AppError('FA409');
    return this.database.withContext(async (client) =>
      (await client.query<{ result: unknown }>('SELECT app.answer_release_request($1, $2, $3) AS result', [requestId, body.approve, reason ?? null]))
        .rows[0].result,
    );
  }
}
