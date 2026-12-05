import { Body as RequestBody, Controller, Get, HttpCode, Inject, Post, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

/** Chave lida no DANFE: o banco tira espaços e pontos e confere o dígito; aqui só o tamanho. */
function keyText(value: unknown): string {
  if (typeof value !== 'string' || value.length > 100) throw new AppError('FA646');
  return value;
}

/**
 * Recebimento de notas pelo app do funcionário: o recebedor lê a chave de cada nota do entregador
 * e, no fim, informa os volumes. As regras (permissão, filial de destino, nota cancelada ou já
 * recebida, busca da nota que falta) ficam no banco.
 */
@Controller('staff-app/goods-receipts')
@UseGuards(SessionGuard)
export class StaffGoodsReceiptController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private run(sql: string, params: unknown[] = []) {
    return this.database.withContext(async (client) => (await client.query<{ result: unknown }>(sql, params)).rows[0].result);
  }

  /** As filiais em que a pessoa recebe e os últimos recebimentos dela. */
  @Get()
  home() {
    return this.run('SELECT app.goods_receipt_home() AS result');
  }

  /** Confere uma chave lida e devolve os dados da nota para a lista da tela. */
  @Post('check')
  @HttpCode(200)
  @Throttle({ default: { limit: 120, ttl: 60_000 } })
  check(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    return this.run('SELECT app.check_goods_receipt_key($1, $2) AS result', [requireUuid(body.branchId), keyText(body.accessKey)]);
  }

  /** Registra a entrega: as notas lidas e a quantidade de volumes. */
  @Post()
  @HttpCode(200)
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  register(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (!Array.isArray(body.accessKeys) || body.accessKeys.length === 0 || body.accessKeys.length > 100) throw new AppError('FA005');
    if (typeof body.volumes !== 'number' || !Number.isInteger(body.volumes)) throw new AppError('FA571');
    return this.run('SELECT app.register_goods_receipt($1, $2, $3::text[], $4) AS result', [
      requireUuid(body.id),
      requireUuid(body.branchId),
      body.accessKeys.map(keyText),
      body.volumes,
    ]);
  }
}

/** Recebimentos na retaguarda: quem recebeu, quando, os volumes e as notas de cada entrega. */
@Controller('admin/goods-receipts')
@UseGuards(SessionGuard)
export class GoodsReceiptController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list(@Query('branch') branch?: string) {
    const branchId = branch ? requireUuid(branch) : null;
    return this.database.withContext(
      async (client) => (await client.query<{ result: unknown }>('SELECT app.goods_receipts($1) AS result', [branchId])).rows[0].result,
    );
  }
}
