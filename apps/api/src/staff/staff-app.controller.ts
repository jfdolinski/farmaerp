import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { createHash } from 'node:crypto';
import { verifyPassword } from '../auth/password.js';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const VERSION = /^\d{1,4}\.\d{1,4}\.\d{1,4}$/;

/** Versão mínima do app do funcionário: a da variável STAFF_APP_MIN_VERSION, ou nenhuma exigência. */
export function staffAppMinVersion(env: Record<string, string | undefined> = process.env): string {
  const value = env.STAFF_APP_MIN_VERSION?.trim();
  return value && VERSION.test(value) ? value : '0.0.0';
}

/**
 * O que o app do funcionário (Suri Equipe) precisa saber antes de entrar. Sem sessão: o app
 * consulta ao abrir e, abaixo da versão mínima, pede a atualização em vez de seguir.
 */
@Controller('staff-app')
export class StaffAppController {
  @Get('version')
  version(): { minVersion: string } {
    return { minVersion: staffAppMinVersion() };
  }
}

const DEVICE_KEY = /^[A-Za-z0-9_-]{43,128}$/;

/** Resumo da chave do aparelho, como o banco guarda. A chave em si não é gravada nem vai para o log. */
export function deviceKeyHash(key: unknown): string {
  if (typeof key !== 'string' || !DEVICE_KEY.test(key)) throw new AppError('FA005');
  return createHash('sha256').update(key).digest('hex');
}

/**
 * Aparelhos autorizados a liberar pelo app com a digital ou o rosto: a pessoa autoriza o próprio
 * celular confirmando a senha, e pode removê-lo. A conferência da chave fica no banco.
 */
@Controller('staff-app/devices')
@UseGuards(SessionGuard)
export class StaffDevicesController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post()
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  async register(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const id = requireUuid(body.id);
    const name = requireText(body, 'name', 80);
    const keyHash = deviceKeyHash(body.key);
    const password = requireText(body, 'password', 200);
    const hash = await this.database.withContext(async (client) =>
      (await client.query<{ hash: string | null }>('SELECT app.current_password_hash() AS hash')).rows[0].hash,
    );
    if (!hash || !(await verifyPassword(hash, password))) throw new AppError('FA409');
    return this.database.withContext(async (client) =>
      (await client.query<{ result: unknown }>('SELECT app.register_staff_device($1, $2, $3) AS result', [id, name, keyHash])).rows[0].result,
    );
  }

  @Post(':id/revoke')
  @HttpCode(200)
  async revoke(@Param('id') id: string) {
    const deviceId = requireUuid(id);
    await this.database.withContext((client) => client.query('SELECT app.revoke_staff_device($1)', [deviceId]));
    return { status: 'revoked' };
  }
}
