import { Controller, Get, Inject } from '@nestjs/common';
import { DatabaseService } from './database.service.js';
import { AppError } from './observability/app-error.js';

@Controller('health')
export class HealthController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get()
  async check(): Promise<{ status: string; database: string; version: string | null }> {
    try {
      await this.database.ping();
    } catch (cause) {
      throw new AppError('FA001', { cause });
    }
    // Impressão digital do código da imagem: a publicação confere se a versão nova está no ar.
    return { status: 'ok', database: 'up', version: process.env.SOURCE_ID || null };
  }
}
