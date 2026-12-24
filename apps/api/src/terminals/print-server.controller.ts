import { createHash } from 'node:crypto';
import { Body as RequestBody, Controller, Get, Headers, HttpCode, Inject, Param, Post, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from './terminal.guard.js';

// 32 bytes em base64url, sem preenchimento: a chave do Suri Impressão e o resumo dela.
const TOKEN = /^[A-Za-z0-9_-]{43}$/;

/** Nomes das impressoras compartilhadas: no máximo 50, de até 100 letras. */
function printerNames(value: unknown): string[] {
  if (!Array.isArray(value) || value.length > 50 || value.some((item) => typeof item !== 'string' || item.length < 1 || item.length > 100)) {
    throw new AppError('FA417');
  }
  return value as string[];
}

/** O caixa apresenta à central o Suri Impressão com que está pareado (só o resumo da chave). */
@Controller('terminals/print-server')
@UseGuards(TerminalGuard)
export class PrintServerIntroductionController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post()
  @HttpCode(200)
  async introduce(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const hash = body.tokenHash;
    if (typeof hash !== 'string' || !TOKEN.test(hash)) throw new AppError('FA417');
    const params = [requireUuid(body.id), Buffer.from(hash, 'base64url'), requireText(body, 'name', 100), requireText(body, 'appVersion', 50)];
    await this.database.withContext((client) => client.query('SELECT app.introduce_print_server($1, $2, $3, $4)', params));
    return { status: 'ok' };
  }
}

/** Sinal de vida do próprio Suri Impressão, com a chave dele: aparece online mesmo com os caixas fechados. */
@Controller('suri-impressao')
export class PrintServerSignalController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post('sinal')
  @HttpCode(200)
  @Throttle({ default: { limit: 60, ttl: 60_000 } })
  async signal(@Headers('authorization') authorization: string | undefined, @RequestBody() rawBody: unknown) {
    const [scheme, token] = (authorization ?? '').split(' ');
    if (scheme?.toLowerCase() !== 'bearer' || !TOKEN.test(token ?? '')) throw new AppError('FA306');
    const body = asBody(rawBody);
    const hash = createHash('sha256').update(token).digest();
    const params = [hash, requireText(body, 'appVersion', 50), printerNames(body.printers)];
    const known = await this.database.withContext(
      async (client) => (await client.query<{ ok: boolean }>('SELECT app.record_print_server_heartbeat($1, $2, $3) AS ok', params)).rows[0].ok,
    );
    // Nunca apresentado, ou removido na retaguarda: espera um caixa apresentar de novo.
    if (!known) throw new AppError('FA306');
    return { status: 'ok' };
  }
}

/** Painel de Terminais: os computadores com o Suri Impressão. */
@Controller('admin/print-servers')
@UseGuards(SessionGuard)
export class PrintServerAdminController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list() {
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM v_print_server ORDER BY branch_name, name, id')).rows,
    );
  }

  @Post(':id/remove')
  @HttpCode(200)
  async remove(@Param('id') id: string) {
    const serverId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.remove_print_server($1)', [serverId]));
    return { status: 'ok' };
  }
}
