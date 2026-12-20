import {
  Body as RequestBody,
  Controller,
  Get,
  HttpCode,
  Inject,
  Param,
  Patch,
  Post,
  Put,
  Req,
  UseGuards,
} from '@nestjs/common';
import { asBody, optionalText, requireText, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { generateTemporaryPassword, hashPassword } from './password.js';
import { hashPin, isAcceptablePin, PIN_ERROR, type PinComplexity, pinMatches } from './pin.js';
import { type AuthenticatedRequest, SessionGuard } from './session.guard.js';

const AUTH_MODES = new Set(['any', 'pin', 'face', 'fingerprint']);

/** Gestão de usuários. Quem pode fazer o quê é decidido pelo banco. */
@Controller('admin/users')
@UseGuards(SessionGuard)
export class UsersController {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  @Get()
  list() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query(
        `SELECT u.id, u.code, u.sales_code, u.name, u.email, u.is_active, u.pdv_auth_mode,
                pol.complexity AS pin_complexity, pol.max_age_days AS pin_max_age_days,
                app.user_pin_set_at(u.id) AS pin_set_at,
                fe.enrolled_at AS face_enrolled_at, fe.enrolled_by_name AS face_enrolled_by_name,
                u.id = ANY (app.user_ids_with_access()) AS has_access,
                COALESCE(
                  (SELECT array_agg(ub.branch_id)
                     FROM v_user_branch ub WHERE ub.user_id = u.id),
                  '{}'
                ) AS branch_ids,
                COALESCE(
                  (SELECT json_agg(json_build_object(
                            'id', ur.id, 'role_id', r.id, 'name', r.name, 'branch_id', ur.branch_id
                          ) ORDER BY r.name)
                     FROM v_user_role ur
                     JOIN v_role r ON r.id = ur.role_id
                    WHERE ur.user_id = u.id),
                  '[]'
                ) AS roles
           FROM v_user_account u
           LEFT JOIN app.face_enrollments() fe ON fe.user_id = u.id
           LEFT JOIN LATERAL app.user_pin_policy_checked(u.id) pol ON true
          WHERE u.platform_user_id IS NULL
          ORDER BY u.is_active DESC, u.name`,
      );
      return rows;
    });
  }

  @Post()
  create(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const name = requireText(body, 'name', 200);
    const email = optionalText(body, 'email', 254);

    return this.database.withContext(async (client) => {
      const { rows: current } = await client.query<{ group_id: string | null }>(
        'SELECT app.current_user_group() AS group_id',
      );
      if (!current[0].group_id) {
        throw new AppError('FA002');
      }
      const { rows } = await client.query<{ id: string; code: string }>(
        `INSERT INTO user_account (economic_group_id, name, email)
         VALUES ($1, $2, $3) RETURNING id, code`,
        [current[0].group_id, name, email],
      );
      return { id: rows[0].id, code: Number(rows[0].code) };
    });
  }

  @Patch(':id')
  async update(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const userId = requireUuid(id);
    const name = requireText(body, 'name', 200);
    const email = optionalText(body, 'email', 254);
    const isActive = body.isActive !== false;

    await this.database.withContext(async (client) => {
      const { rowCount } = await client.query(
        `UPDATE user_account
            SET name = $2, email = $3, is_active = $4
          WHERE id = $1 AND deleted_at IS NULL`,
        [userId, name, email, isActive],
      );
      if (rowCount === 0) {
        throw new AppError('FA002');
      }
    });
    return { status: 'ok' };
  }

  @Put(':id/branches')
  async setBranches(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const userId = requireUuid(id);
    const { branchIds } = asBody(rawBody);
    if (!Array.isArray(branchIds)) {
      throw new AppError('FA005');
    }
    const wanted = [...new Set(branchIds.map(requireUuid))];

    await this.database.withContext(async (client) => {
      const { rows: allowed } = await client.query<{ ok: boolean }>(
        'SELECT app.can_manage_user($1) AS ok',
        [userId],
      );
      if (!allowed[0].ok) {
        throw new AppError('FA002');
      }
      await client.query(
        `UPDATE user_branch SET deleted_at = now()
          WHERE user_id = $1 AND deleted_at IS NULL AND NOT (branch_id = ANY ($2::uuid[]))`,
        [userId, wanted],
      );
      await client.query(
        `INSERT INTO user_branch (user_id, branch_id)
         SELECT $1, wanted.branch_id
           FROM unnest($2::uuid[]) AS wanted(branch_id)
          WHERE NOT EXISTS (
            SELECT 1 FROM user_branch ub
             WHERE ub.user_id = $1 AND ub.branch_id = wanted.branch_id AND ub.deleted_at IS NULL
          )`,
        [userId, wanted],
      );
    });
    return { status: 'ok' };
  }

  /** A senha aparece uma única vez, só nesta resposta. */
  @Post(':id/temporary-password')
  @HttpCode(200)
  async temporaryPassword(
    @Param('id') id: string,
    @Req() request: AuthenticatedRequest,
  ) {
    const userId = requireUuid(id);
    const temporaryPassword = generateTemporaryPassword();
    const hash = await hashPassword(temporaryPassword);
    await this.database.withContext((client) =>
      client.query('SELECT app.set_temporary_password($1, $2, $3)', [
        userId,
        hash,
        request.ip ?? '',
      ]),
    );
    return { temporaryPassword };
  }

  /** PIN do PDV, definido por quem pode gerar senha temporária para a pessoa. */
  @Post(':id/pin')
  @HttpCode(200)
  async pin(
    @Param('id') id: string,
    @RequestBody() rawBody: unknown,
    @Req() request: AuthenticatedRequest,
  ) {
    const userId = requireUuid(id);
    const pin = asBody(rawBody).pin;
    // A regra do perfil da pessoa e os últimos PINs dela (só para quem pode definir o PIN).
    const context = await this.database.withContext(
      async (client) =>
        (await client.query<{ c: { complexity: PinComplexity; recent: string[] } }>('SELECT app.user_pin_check_context($1) AS c', [userId])).rows[0].c,
    );
    if (!isAcceptablePin(pin, context.complexity)) throw new AppError(PIN_ERROR[context.complexity]);
    if (context.complexity === 'strong') {
      for (const previous of context.recent) {
        if (await pinMatches(pin, previous)) throw new AppError('FA642');
      }
    }
    const hash = await hashPin(pin);
    await this.database.withContext((client) =>
      client.query('SELECT app.set_user_pin($1, $2, $3)', [userId, hash, request.ip ?? '']),
    );
    return { status: 'ok' };
  }

  /** Código de vendas escolhido (1 a 9 dígitos); vazio volta ao sequencial. */
  @Post(':id/sales-code')
  @HttpCode(200)
  async salesCode(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const userId = requireUuid(id);
    const code = asBody(rawBody).code;
    if (code !== null && (typeof code !== 'number' || !Number.isSafeInteger(code))) throw new AppError('FA639');
    await this.database.withContext((client) => client.query('SELECT app.set_user_sales_code($1, $2)', [userId, code]));
    return { code };
  }

  /** Apaga o rosto e revoga o consentimento (a própria pessoa ou quem pode definir o PIN dela). */
  @Post(':id/revoke-face')
  @HttpCode(200)
  async revokeFace(@Param('id') id: string, @Req() request: AuthenticatedRequest) {
    const userId = requireUuid(id);
    await this.database.withContext((client) =>
      client.query('SELECT app.revoke_face($1, $2)', [userId, request.ip ?? '']),
    );
    return { status: 'ok' };
  }

  /** Forma de entrar no PDV (qualquer uma, só PIN, só câmera ou só digital). Mesma regra do PIN. */
  @Post(':id/auth-mode')
  @HttpCode(200)
  async authMode(
    @Param('id') id: string,
    @RequestBody() rawBody: unknown,
    @Req() request: AuthenticatedRequest,
  ) {
    const userId = requireUuid(id);
    const mode = asBody(rawBody).mode;
    if (typeof mode !== 'string' || !AUTH_MODES.has(mode)) throw new AppError('FA819');
    await this.database.withContext((client) =>
      client.query('SELECT app.set_user_auth_mode($1, $2, $3)', [userId, mode, request.ip ?? '']),
    );
    return { status: 'ok' };
  }
}
