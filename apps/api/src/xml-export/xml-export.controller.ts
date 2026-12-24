import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Res, StreamableFile, UseGuards } from '@nestjs/common';
import type { Response } from 'express';
import { createReadStream } from 'node:fs';
import { stat } from 'node:fs/promises';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { xmlExportDir, xmlExportFile } from './xml-export.service.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;

/** Exportação de XML para o contador (Fiscal › Exportar XML). As regras e a permissão ficam no banco. */
@Controller('admin/fiscal/xml-exports')
@UseGuards(SessionGuard)
export class XmlExportController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private query<T>(sql: string, params: unknown[] = []): Promise<T> {
    return this.database.withContext(async (client) => (await client.query<{ x: T }>(sql, params)).rows[0].x);
  }

  /** Empresas e filiais que a pessoa pode exportar e as últimas exportações. */
  @Get()
  list() {
    return this.query('SELECT app.xml_export_list() AS x');
  }

  @Post()
  @HttpCode(201)
  async create(@RequestBody() raw: unknown) {
    const body = asBody(raw);
    const { from, to, kinds } = body;
    if (typeof from !== 'string' || !DAY.test(from) || typeof to !== 'string' || !DAY.test(to)
      || !Array.isArray(kinds) || kinds.length > 6 || kinds.some((kind) => typeof kind !== 'string' || kind.length > 20)) {
      throw new AppError('FA005');
    }
    const branch = body.branchId === null || body.branchId === undefined || body.branchId === '' ? null : requireUuid(body.branchId);
    const id = await this.query<string>('SELECT app.xml_export_request($1, $2, $3, $4, $5) AS x', [requireUuid(body.companyId), branch, from, to, kinds]);
    return { id };
  }

  /** Baixa uma parte do arquivo. */
  @Get(':id/parts/:part')
  async download(@Param('id') id: string, @Param('part') rawPart: string, @Res({ passthrough: true }) res: Response) {
    const exportId = requireUuid(id);
    if (!/^\d{1,4}$/.test(rawPart)) throw new AppError('FA005');
    const part = Number(rawPart);
    const { file_name: name } = await this.query<{ file_name: string }>('SELECT app.xml_export_download($1, $2) AS x', [exportId, part]);
    const path = xmlExportFile(xmlExportDir(), exportId, part);
    // O banco diz que está pronta, mas o arquivo sumiu do disco (servidor sem volume, nova publicação).
    const info = await stat(path).catch(() => null);
    if (!info?.isFile()) throw new AppError('FA421');
    res.setHeader('Content-Type', 'application/zip');
    res.setHeader('Content-Length', String(info.size));
    res.setHeader('Content-Disposition', `attachment; filename="${name}"`);
    res.setHeader('Cache-Control', 'private, no-store');
    return new StreamableFile(createReadStream(path));
  }
}
