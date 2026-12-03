import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Req, UseGuards } from '@nestjs/common';
import { asBody, Body, optionalText, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { generateTemporaryPassword, hashPassword } from './password.js';
import { AllowWhileViewing, type AuthenticatedRequest, SessionGuard } from './session.guard.js';

const BRANCH_FIELDS = ['name', 'state', 'pmcRegion', 'postalCode', 'street', 'streetNumber', 'complement', 'district', 'city', 'cityCode', 'phone'];

function nested(body: Body, field: string): Body {
  const value = body[field];
  if (value === undefined || value === null) return {};
  return asBody(value);
}

/**
 * Plataforma: empresas como clientes separados. Só o administrador da plataforma (o banco confere).
 * A senha temporária do administrador da empresa nova aparece uma única vez, nesta resposta.
 */
@Controller('platform/tenants')
@UseGuards(SessionGuard)
export class PlatformController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list() {
    return this.database.withContext(async (client) => (await client.query('SELECT * FROM app.list_tenants()')).rows);
  }

  @Post()
  async create(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const branchBody = nested(body, 'branch');
    const adminBody = nested(body, 'admin');
    const branch: Record<string, string | null> = {};
    for (const field of BRANCH_FIELDS) branch[field] = optionalText(branchBody, field, 150);
    const data = {
      groupName: optionalText(body, 'groupName', 200) ?? '',
      cnpj: requireText(body, 'cnpj', 30),
      legalName: optionalText(body, 'legalName', 200),
      tradeName: optionalText(body, 'tradeName', 200),
      branch,
      admin: { name: optionalText(adminBody, 'name', 200) ?? '', email: optionalText(adminBody, 'email', 254) ?? '' },
    };
    const temporaryPassword = generateTemporaryPassword();
    const hash = await hashPassword(temporaryPassword);
    const created = await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ result: Record<string, string> | null }>(
        'SELECT app.create_tenant($1::jsonb, $2) AS result',
        [JSON.stringify(data), hash],
      );
      return rows[0].result;
    });
    if (!created) throw new AppError('FA000');
    return { ...created, temporaryPassword };
  }
}

/** Entrar num cliente só para ver, e sair. O banco confere quem é e registra cada entrada. */
@Controller('platform/access')
@UseGuards(SessionGuard)
export class PlatformAccessController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post('leave')
  @HttpCode(200)
  @AllowWhileViewing()
  async leave(@Req() request: AuthenticatedRequest) {
    await this.database.withContext((client) => client.query('SELECT app.leave_tenant($1)', [request.sessionTokenHash]));
    return { status: 'ok' };
  }

  @Post(':groupId')
  @HttpCode(200)
  async enter(@Param('groupId') groupId: string, @Req() request: AuthenticatedRequest) {
    const id = requireUuid(groupId);
    await this.database.withContext((client) => client.query('SELECT app.enter_tenant($1, $2)', [request.sessionTokenHash, id]));
    return { status: 'ok' };
  }
}

/** Entradas da plataforma nos dados do cliente, para ele conferir. */
@Controller('admin/platform-access')
@UseGuards(SessionGuard)
export class PlatformAccessLogController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  list() {
    return this.database.withContext(async (client) => (await client.query('SELECT * FROM app.list_platform_access()')).rows);
  }
}
