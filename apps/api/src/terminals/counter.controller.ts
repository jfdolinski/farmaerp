import { Body as RequestBody, Controller, Get, Headers, HttpCode, Inject, Param, Post, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { createHash, randomInt } from 'node:crypto';
import { generateSessionToken, hashSessionToken } from '../auth/password.js';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

// 32 bytes em base64url, sem preenchimento: a chave do celular.
const TOKEN = /^[A-Za-z0-9_-]{43}$/;
const VERSION = /^\d{1,4}\.\d{1,4}\.\d{1,4}$/;
const INSTANT = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$/;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
/** O que cabe num envio: o resto vai no seguinte. */
const MAX_ROWS = 200;

/** Letras e números que não se confundem na leitura (sem 0, O, 1 e I). */
const CODE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
const CODE_LENGTH = 8;

/** Resumo do código, como o banco guarda. Aceita minúsculas, espaços e hífen, como a pessoa digita. */
export function counterCodeHash(code: unknown): string {
  const value = typeof code === 'string' && code.length <= 40 ? code.toUpperCase().replace(/[\s-]/g, '') : '';
  if (value.length !== CODE_LENGTH || [...value].some((char) => !CODE_ALPHABET.includes(char))) throw new AppError('FA474');
  return createHash('sha256').update(value).digest('hex');
}

const bad = (): never => {
  throw new AppError('FA476');
};
const isOneOf = <T extends string>(value: unknown, options: readonly T[]): value is T => options.includes(value as T);
/** Número dentro da faixa; ausente vale null. */
function numberIn(value: unknown, min: number, max: number, whole = true): number | null {
  if (value === undefined || value === null) return null;
  if (typeof value !== 'number' || !Number.isFinite(value) || value < min || value > max || (whole && !Number.isInteger(value))) return bad();
  return value;
}
const instant = (value: unknown): string =>
  typeof value === 'string' && INSTANT.test(value) && !Number.isNaN(Date.parse(value)) ? value : bad();
const version = (value: unknown): string => (typeof value === 'string' && VERSION.test(value) ? value : bad());
const rows = (value: unknown): Record<string, unknown>[] =>
  Array.isArray(value) && value.length <= MAX_ROWS && value.every((row) => row !== null && typeof row === 'object') ? value : bad();

/** Só os campos conhecidos, conferidos: nada mais do que o celular mandar chega ao banco. */
export function counterData(raw: unknown) {
  const body = asBody(raw);
  const station = body.station ?? null;
  const charging = body.charging ?? null;
  if (station !== null && !isOneOf(station, ['desk', 'door'])) return bad();
  if (charging !== null && typeof charging !== 'boolean') return bad();
  return {
    sentAt: instant(body.sentAt),
    appVersion: version(body.appVersion),
    station,
    counting: body.counting === true,
    waiting: numberIn(body.waiting, 0, 200),
    staff: numberIn(body.staff, 0, 200),
    battery: numberIn(body.battery, 0, 100),
    charging,
    temperature: numberIn(body.temperature, -40, 120, false),
    rate: numberIn(body.rate, 0, 100, false),
    events: rows(body.events).map((row) => {
      if (typeof row.id !== 'string' || !UUID.test(row.id)) return bad();
      if (!isOneOf(row.kind, ['attended', 'walked_out', 'unknown', 'entered', 'left'])) return bad();
      const waited = numberIn(row.waited, 0, 86_400);
      const staff = row.staff ?? null;
      if (staff !== null && !isOneOf(staff, ['none', 'busy', 'free'])) return bad();
      if ((waited !== null) !== (row.kind === 'attended' || row.kind === 'walked_out')) return bad();
      if ((staff !== null) !== (row.kind === 'walked_out')) return bad();
      return { id: row.id, kind: row.kind, at: instant(row.at), waited, staff };
    }),
    slots: rows(body.slots).map((row) => {
      if (!isOneOf(row.station, ['desk', 'door'])) return bad();
      return {
        station: row.station,
        at: instant(row.at),
        seconds: numberIn(row.seconds, 0, 600) ?? bad(),
        battery: numberIn(row.battery, 0, 100),
        temperature: numberIn(row.temperature, -40, 120, false),
      };
    }),
  };
}

/** O celular do Suri Contador: troca o código por uma chave e manda os números. Nunca recebe imagem. */
@Controller('suri-contador')
export class CounterSignalController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post('vincular')
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  async link(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const token = generateSessionToken();
    const params = [counterCodeHash(body.code), hashSessionToken(token), version(body.appVersion)];
    const linked = await this.database.withContext(async (client) =>
      (await client.query<{ x: { name: string; branch: string } }>('SELECT app.redeem_counter_link($1, $2, $3) AS x', params)).rows[0].x,
    );
    return { token, ...linked };
  }

  @Post('dados')
  @HttpCode(200)
  @Throttle({ default: { limit: 120, ttl: 60_000 } })
  async data(@Headers('authorization') authorization: string | undefined, @RequestBody() rawBody: unknown) {
    const [scheme, token] = (authorization ?? '').split(' ');
    if (scheme?.toLowerCase() !== 'bearer' || !TOKEN.test(token ?? '')) throw new AppError('FA475');
    const data = counterData(rawBody);
    const known = await this.database.withContext(
      async (client) =>
        (await client.query<{ ok: boolean }>('SELECT app.record_counter_data($1, $2::jsonb) AS ok', [hashSessionToken(token), JSON.stringify(data)])).rows[0].ok,
    );
    if (!known) throw new AppError('FA475');
    return { status: 'ok' };
  }
}

/** Painel de Terminais: os celulares com o Suri Contador. */
@Controller('admin/counters')
@UseGuards(SessionGuard)
export class CounterAdminController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list() {
    return this.database.withContext(
      async (client) => (await client.query('SELECT * FROM v_counter_device ORDER BY branch_name, name, id')).rows,
    );
  }

  /** Código para digitar no celular. Aparece só agora: a central guarda o resumo. */
  @Post()
  @HttpCode(200)
  async create(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const branchId = requireUuid(body.branchId);
    if (typeof body.name !== 'string' || body.name.trim() === '' || body.name.trim().length > 60) throw new AppError('FA477');
    const code = Array.from({ length: CODE_LENGTH }, () => CODE_ALPHABET[randomInt(CODE_ALPHABET.length)]).join('');
    const params = [branchId, body.name, counterCodeHash(code)];
    const link = await this.database.withContext(async (client) =>
      (await client.query<{ x: { id: string; expiresAt: string } }>('SELECT app.create_counter_link($1, $2, $3) AS x', params)).rows[0].x,
    );
    return { code: `${code.slice(0, 4)}-${code.slice(4)}`, expiresAt: link.expiresAt };
  }

  @Post(':id/remove')
  @HttpCode(200)
  async remove(@Param('id') id: string) {
    const deviceId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.remove_counter_device($1)', [deviceId]));
    return { status: 'ok' };
  }
}
