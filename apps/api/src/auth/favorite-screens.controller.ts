import { Body as RequestBody, Controller, Get, Inject, Put, UseGuards } from '@nestjs/common';
import { asBody } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { SessionGuard } from './session.guard.js';

/** Telas favoritas do menu da retaguarda, de quem está usando. O caminho é conferido no banco (FA299). */
@Controller('admin/favorite-screens')
@UseGuards(SessionGuard)
export class FavoriteScreensController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get()
  list() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: string[] }>('SELECT app.my_favorite_screens() AS r');
      return rows[0].r;
    });
  }

  @Put()
  set(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (typeof body.href !== 'string' || body.href.length > 100 || typeof body.favorite !== 'boolean') throw new AppError('FA299');
    const { href, favorite } = body;
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ r: string[] }>('SELECT app.set_favorite_screen($1, $2) AS r', [href, favorite]);
      return rows[0].r;
    });
  }
}
