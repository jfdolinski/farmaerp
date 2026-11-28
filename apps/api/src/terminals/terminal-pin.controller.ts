import { Body as RequestBody, Controller, HttpCode, Inject, Param, Post, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { hashPin, isAcceptablePin, PIN_ERROR, type PinComplexity, pinMatches } from '../auth/pin.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from './terminal.guard.js';

interface PinContext {
  pin_hash: string | null;
  complexity: PinComplexity;
  max_age_days: number | null;
  recent: string[];
}

/**
 * PIN vencido trocado no PDV: o caixa manda o PIN atual e o novo da pessoa. A central confere o
 * atual, a regra do perfil (o forte não repete os 3 últimos) e grava o hash do novo. Os PINs abertos
 * nunca vão para o banco nem para o log.
 */
@Controller('terminals/users')
@UseGuards(TerminalGuard)
export class TerminalPinController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post(':id/pin')
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  async change(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const userId = requireUuid(id);
    const body = asBody(rawBody);
    const current = body.currentPin;
    const next = body.newPin;
    if (typeof current !== 'string' || typeof next !== 'string') throw new AppError('FA005');
    const context = await this.database.withContext(
      async (client) => (await client.query<{ c: PinContext }>('SELECT app.terminal_pin_context($1) AS c', [userId])).rows[0].c,
    );
    // PIN atual errado: a mesma mensagem do PDV (não diz se a pessoa existe).
    if (!context.pin_hash || !(await pinMatches(current, context.pin_hash))) throw new AppError('FA966');
    if (!isAcceptablePin(next, context.complexity)) throw new AppError(PIN_ERROR[context.complexity]);
    if (await pinMatches(next, context.pin_hash)) throw new AppError('FA643');
    if (context.complexity === 'strong') {
      for (const previous of context.recent) {
        if (await pinMatches(next, previous)) throw new AppError('FA642');
      }
    }
    const hash = await hashPin(next);
    const pinSetAt = await this.database.withContext(
      async (client) => (await client.query<{ at: Date }>('SELECT app.terminal_set_user_pin($1, $2) AS at', [userId, hash])).rows[0].at,
    );
    return { pinHash: hash, pinSetAt: pinSetAt.toISOString() };
  }
}
