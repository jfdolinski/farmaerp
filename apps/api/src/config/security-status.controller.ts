import { Controller, Get, Inject, UseGuards } from '@nestjs/common';
import { SessionGuard } from '../auth/session.guard.js';
import { DatabaseService } from '../database.service.js';
import { exampleSecretsInUse } from './environment.js';

/**
 * Avisos de configuração insegura, na Plataforma. Só o administrador da plataforma (o banco
 * confere) e só os nomes das variáveis: nenhum valor sai da API.
 */
@Controller('platform/security-status')
@UseGuards(SessionGuard)
export class SecurityStatusController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  async status() {
    await this.database.withContext((client) => client.query('SELECT app.require_platform_admin()'));
    return { exampleSecrets: exampleSecretsInUse() };
  }
}
