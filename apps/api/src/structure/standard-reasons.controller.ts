import { Body as RequestBody, Controller, Get, Inject, Param, Post, Put, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const placeList = (value: unknown): string[] => {
  if (!Array.isArray(value) || value.length > 200 || !value.every((place) => typeof place === 'string' && place.length <= 60)) {
    throw new AppError('FA438');
  }
  return value as string[];
};

/** Só os campos conhecidos, com tamanho e tipo conferidos. As regras ficam no banco (FA437 e FA438). */
export function reasonData(rawBody: unknown) {
  const body = asBody(rawBody);
  if (typeof body.reason !== 'string' || body.reason.length > 300 || typeof body.active !== 'boolean') throw new AppError('FA438');
  return { reason: body.reason, places: placeList(body.places), defaultPlaces: placeList(body.defaultPlaces), active: body.active };
}

/** Rotas do cadastro de motivos, iguais nos dois donos. `options` é o que os campos de motivo das telas leem. */
abstract class StandardReasons {
  protected abstract readonly platform: boolean;
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get('options')
  options() {
    return this.rows('SELECT * FROM app.standard_reasons($1)');
  }

  @Get()
  list() {
    return this.rows('SELECT * FROM app.list_standard_reasons($1)');
  }

  @Post()
  create(@RequestBody() body: unknown) {
    return this.save(null, body);
  }

  @Put(':id')
  update(@Param('id') id: string, @RequestBody() body: unknown) {
    return this.save(requireUuid(id), body);
  }

  private rows(sql: string) {
    return this.database.withContext(async (client) => (await client.query(sql, [this.platform])).rows as unknown[]);
  }

  private save(id: string | null, body: unknown) {
    const data = reasonData(body);
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.save_standard_reason($1, $2, $3::jsonb) AS id', [
        this.platform,
        id,
        JSON.stringify(data),
      ]);
      return { id: rows[0].id };
    });
  }
}

/** Motivos padrão do cliente. */
@Controller('admin/standard-reasons')
@UseGuards(SessionGuard)
export class StandardReasonsController extends StandardReasons {
  protected readonly platform = false;
}

/** Motivos das telas da Plataforma: o banco só atende o administrador dela. */
@Controller('platform/standard-reasons')
@UseGuards(SessionGuard)
export class PlatformStandardReasonsController extends StandardReasons {
  protected readonly platform = true;
}
