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
      (afterAt && (afterAt.length > 40 || Number.isNaN(Date.parse(afterAt.replace(' ', 'T'))))) ||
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
