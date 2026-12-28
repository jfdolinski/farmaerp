import { Controller, Get, Inject, Param, Res, UseGuards } from '@nestjs/common';
import type { Response } from 'express';
import { requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from './terminal.guard.js';

/** Imagem do produto vendido por peso, para o PDV guardar e mostrar na tela de escolha. */
@Controller('terminals/product-images')
@UseGuards(TerminalGuard)
export class TerminalProductImageController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get(':id')
  async image(@Param('id') id: string, @Res() res: Response) {
    const imageId = requireUuid(id);
    const row = await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ content: Buffer }>(
        'SELECT * FROM app.pdv_product_image($1)',
        [imageId],
      );
      return rows[0];
    });
    if (!row) throw new AppError('FA006');
    // O conteúdo não muda: outra imagem é outro id.
    res.setHeader('Cache-Control', 'private, max-age=31536000, immutable');
    res.setHeader('Content-Type', 'image/webp');
    res.setHeader('Content-Length', String(row.content.length));
    res.end(row.content);
  }
}
