import {
  Body as RequestBody,
  Controller,
  Get,
  Headers,
  HttpCode,
  Inject,
  Param,
  Post,
  Put,
  Query,
  Req,
  Res,
  UseGuards,
} from '@nestjs/common';
import type { Request, Response } from 'express';
import { finished } from 'node:stream/promises';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

/** Até 1 MB, como o banco confere. A retaguarda já reduz a imagem antes de enviar. */
export const LABEL_IMAGE_MAX_BYTES = 1024 * 1024;
const TYPES = new Set(['image/jpeg', 'image/png', 'image/webp']);
const TEMPLATE_FIELDS = [
  'name',
  'pageWidth',
  'pageHeight',
  'marginTop',
  'marginLeft',
  'columns',
  'rows',
  'labelWidth',
  'labelHeight',
  'gapX',
  'gapY',
  'elements',
  'isActive',
];

/** Descarta o resto do envio antes de recusar, para quem enviou ver o motivo. */
async function refuse(request: Request): Promise<never> {
  const declared = Number(request.headers['content-length']);
  if (Number.isSafeInteger(declared) && declared <= 4 * LABEL_IMAGE_MAX_BYTES && !request.readableEnded) {
    request.resume();
    await finished(request).catch(() => undefined);
  }
  throw new AppError('FA351');
}

/**
 * Etiquetas: modelos e imagens do grupo. Quem pode ver e alterar é decidido no banco
 * (products.view para ver, labels.manage para alterar).
 */
@Controller('admin')
@UseGuards(SessionGuard)
export class LabelsController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get('label-templates')
  templates() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ data: unknown }>('SELECT app.label_templates() AS data');
      return rows[0].data;
    });
  }

  @Post('label-templates')
  create(@RequestBody() body: unknown) {
    return this.save(null, body);
  }

  @Put('label-templates/:id')
  @HttpCode(200)
  update(@Param('id') id: string, @RequestBody() body: unknown) {
    return this.save(requireUuid(id), body);
  }

  /** Só repassa os campos do modelo: quem valida as medidas e os elementos é o banco. */
  private save(id: string | null, raw: unknown) {
    const body = asBody(raw);
    const data = Object.fromEntries(TEMPLATE_FIELDS.filter((field) => field in body).map((field) => [field, body[field]]));
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ id: string }>('SELECT app.save_label_template($1, $2::jsonb) AS id', [
        id,
        JSON.stringify(data),
      ]);
      return { id: rows[0].id };
    });
  }

  /** Imagem para as etiquetas, em corpo binário; o nome vem em ?name=. */
  @Put('label-images')
  async upload(@Req() request: Request, @Query('name') name?: string) {
    const mime = String(request.headers['content-type'] ?? '')
      .split(';')[0]
      .trim()
      .toLowerCase();
    const declared = Number(request.headers['content-length']);
    if (!TYPES.has(mime) || !Number.isSafeInteger(declared) || declared < 1 || declared > LABEL_IMAGE_MAX_BYTES) {
      return refuse(request);
    }
    const chunks: Buffer[] = [];
    let total = 0;
    for await (const chunk of request as AsyncIterable<Buffer>) {
      total += chunk.length;
      if (total > LABEL_IMAGE_MAX_BYTES) return refuse(request);
      chunks.push(chunk);
    }
    const content = Buffer.concat(chunks);
    if (content.length !== declared) throw new AppError('FA351');
    return this.database.withContext(async (client) => {
      const { rows } = await client.query<{ data: unknown }>('SELECT app.save_label_image($1, $2, $3) AS data', [
        typeof name === 'string' ? name.slice(0, 200) : null,
        mime,
        content,
      ]);
      return rows[0].data;
    });
  }

  @Get('label-images/:id')
  async image(@Param('id') id: string, @Headers('if-none-match') ifNoneMatch: string | undefined, @Res() response: Response) {
    const imageId = requireUuid(id);
    const image = await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ mime: string; sha256: string; content: Buffer }>(
        'SELECT * FROM app.label_image_content($1)',
        [imageId],
      );
      return rows[0] ?? null;
    });
    if (!image) throw new AppError('FA006');
    const etag = `"${image.sha256}"`;
    response.setHeader('ETag', etag);
    // A imagem de um id nunca muda (o conteúdo é imutável): pode ficar guardada no navegador de quem entrou.
    response.setHeader('Cache-Control', 'private, max-age=86400');
    if (ifNoneMatch === etag) {
      response.status(304).end();
      return;
    }
    response.status(200).type(image.mime).send(image.content);
  }
}
