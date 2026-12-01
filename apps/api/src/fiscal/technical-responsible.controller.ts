import { Body as RequestBody, Controller, Delete, Get, HttpCode, Inject, Param, Put, UseGuards } from '@nestjs/common';
import { asBody, optionalText } from '../common/parse.js';
import { SessionGuard } from '../auth/session.guard.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { seal } from './secret-box.js';

/** CSRT: código alfanumérico de 16 a 36 caracteres (NT 2018.005, item 2.1). */
const CSRT = /^[0-9A-Za-z]{16,36}$/;
const STATE = /^[A-Za-z]{2}$/;

/** Contexto da cifra do CSRT: o código de uma UF, copiado para outra linha, não abre. */
export const csrtContext = (state: string) => `csrt:${state.toUpperCase()}`;

/**
 * Responsável técnico das notas (infRespTec) e o CSRT de cada UF. Só o administrador da plataforma
 * (o banco confere). O CSRT entra e é cifrado aqui; nunca volta para a tela nem para o log.
 */
@Controller('platform/technical-responsible')
@UseGuards(SessionGuard)
export class TechnicalResponsibleController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  show() {
    return this.database.withContext(async (client) => (await client.query('SELECT app.technical_responsible() AS r')).rows[0].r);
  }

  @Put()
  @HttpCode(200)
  async save(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    await this.database.withContext((client) =>
      client.query('SELECT app.set_technical_responsible($1, $2, $3, $4)', [
        optionalText(body, 'cnpj', 30),
        optionalText(body, 'contact', 120),
        optionalText(body, 'email', 120),
        optionalText(body, 'phone', 30),
      ]),
    );
    return { status: 'ok' };
  }

  @Put('csrt')
  @HttpCode(200)
  async saveCsrt(@RequestBody() rawBody: unknown) {
    const { state, csrtId, csrt } = asBody(rawBody);
    const id = typeof csrtId === 'string' ? Number(csrtId) : csrtId;
    if (typeof state !== 'string' || !STATE.test(state.trim()) || typeof id !== 'number' || !Number.isInteger(id)
        || id < 1 || id > 99 || typeof csrt !== 'string' || !CSRT.test(csrt.trim())) {
      throw new AppError('FA706');
    }
    const uf = state.trim().toUpperCase();
    await this.database.withContext(async (client) => {
      // Confere a permissão antes de cifrar.
      await client.query('SELECT app.technical_responsible()');
      const sealed = seal(Buffer.from(csrt.trim(), 'utf8'), csrtContext(uf));
      await client.query('SELECT app.set_technical_responsible_csrt($1, $2::smallint, $3)', [uf, id, sealed]);
    });
    return { status: 'ok' };
  }

  @Delete('csrt/:state')
  @HttpCode(200)
  async clearCsrt(@Param('state') state: string) {
    if (!STATE.test(state)) throw new AppError('FA706');
    await this.database.withContext((client) => client.query('SELECT app.clear_technical_responsible_csrt($1)', [state.toUpperCase()]));
    return { status: 'ok' };
  }
}
