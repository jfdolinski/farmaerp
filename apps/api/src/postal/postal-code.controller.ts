import { Controller, Get, Inject, Param, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from '../terminals/terminal.guard.js';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
import { PostalCodeService, searchParams } from './postal-code.service.js';

/** CEP e rua pela retaguarda (qualquer pessoa logada: é dado público, usado em todos os endereços). */
@Controller('admin/postal-codes')
@UseGuards(SessionGuard)
@Throttle({ default: { limit: 120, ttl: 60_000 } })
export class PostalCodesController {
  constructor(@Inject(PostalCodeService) private readonly postal: PostalCodeService) {}

  @Get()
  search(@Query() query: Record<string, unknown>) {
    return this.postal.search(searchParams(query));
  }

  @Get(':postalCode')
  find(@Param('postalCode') postalCode: string) {
    return this.postal.find(postalCode);
  }
}

/** O mesmo para o caixa (o PDV usa a base local sem internet e esta consulta com internet). */
/**
 * Horário do cursor como o banco devolve (texto do PostgreSQL, "2026-11-30 02:24:47.849322+00") ou em
 * ISO. O fuso de duas casas ("+00") não é aceito pelo Date.parse do JavaScript: confere o formato e a
 * data com o fuso completo.
 */
export function isCursorTime(text: string): boolean {
  const match = /^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?)(Z|[+-]\d{2}(?::?\d{2})?)?$/.exec(text);
  if (!match) return false;
  const zone = match[3] ?? 'Z';
  const offset = zone === 'Z' ? zone : `${zone.slice(0, 3)}:${zone.slice(3).replace(':', '') || '00'}`;
  return !Number.isNaN(Date.parse(`${match[1]}T${match[2].slice(0, 12)}${offset}`));
}

@Controller('terminals/postal-codes')
@UseGuards(TerminalGuard)
@Throttle({ default: { limit: 120, ttl: 60_000 } })
export class TerminalPostalCodesController {
  constructor(
    @Inject(PostalCodeService) private readonly postal: PostalCodeService,
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get()
  search(@Query() query: Record<string, unknown>) {
    return this.postal.search(searchParams(query));
  }

  /**
   * CEPs da cidade da loja para o caixa guardar (sem internet, o endereço continua saindo pelo CEP).
   * Em partes: o caixa manda o horário (texto, como veio) e o id do último que recebeu.
   */
  @Get('city')
  city(@Query('afterAt') afterAt?: string, @Query('afterId') afterId?: string) {
    if (
      (afterAt && !isCursorTime(afterAt)) ||
      (afterAt && !afterId) ||
      (afterId && !UUID.test(afterId))
    ) {
      throw new AppError('FA005');
    }
    return this.database.withContext(async (client) =>
      (await client.query('SELECT * FROM app.pdv_postal_codes($1, $2, 1000)', [afterAt || null, afterId || null])).rows,
    );
  }

  @Get(':postalCode')
  find(@Param('postalCode') postalCode: string) {
    return this.postal.find(postalCode);
  }
}
