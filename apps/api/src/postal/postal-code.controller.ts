import { Controller, Get, Inject, Param, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { TerminalGuard } from '../terminals/terminal.guard.js';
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
