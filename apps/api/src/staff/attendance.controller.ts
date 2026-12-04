import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';

const DAY = /^\d{4}-\d{2}-\d{2}$/;

function finite(value: unknown): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) throw new AppError('FA005');
  return value;
}

/** Número, ou nulo quando o campo veio vazio. */
function optionalNumber(value: unknown): number | null {
  return value === undefined || value === null || value === '' ? null : finite(value);
}

/**
 * Comparecimento pelo app do funcionário: registrar a presença com a posição do celular naquele
 * momento e ver as próprias presenças. A conferência do raio da filial fica no banco, e a posição
 * não é guardada nem vai para o log.
 */
@Controller('staff-app/attendance')
@UseGuards(SessionGuard)
export class StaffAttendanceController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  private run(sql: string, params: unknown[] = []) {
    return this.database.withContext(async (client) => (await client.query<{ result: unknown }>(sql, params)).rows[0].result);
  }

  @Post()
  @HttpCode(200)
  @Throttle({ default: { limit: 20, ttl: 60_000 } })
  register(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    if (body.mocked !== undefined && typeof body.mocked !== 'boolean') throw new AppError('FA005');
    const data = {
      id: body.id === undefined || body.id === null ? null : requireUuid(body.id),
      latitude: finite(body.latitude),
      longitude: finite(body.longitude),
      accuracy: finite(body.accuracy),
      mocked: body.mocked === true,
    };
    return this.run('SELECT app.register_attendance($1::jsonb) AS result', [JSON.stringify(data)]);
  }

  @Get()
  mine() {
    return this.run('SELECT app.my_attendance() AS result');
  }
}

/**
 * Comparecimento na retaguarda: quem registrou presença na filial no dia e quem não registrou
 * (attendance.view na filial), e a localização da filial (structure.manage).
 */
@Controller('admin/attendance')
@UseGuards(SessionGuard)
export class AttendanceController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Get()
  report(@Query('branch') branch?: string, @Query('day') day?: string) {
    if (day !== undefined && day !== '' && (!DAY.test(day) || Number.isNaN(Date.parse(day)))) throw new AppError('FA005');
    const branchId = branch ? requireUuid(branch) : null;
    return this.database.withContext(async (client) =>
      (await client.query<{ result: unknown }>('SELECT app.attendance_report($1, $2::date) AS result', [branchId, day || null])).rows[0].result,
    );
  }

  @Post('branches/:id/location')
  @HttpCode(200)
  async setLocation(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    const branchId = requireUuid(id);
    const body = asBody(rawBody);
    const latitude = optionalNumber(body.latitude);
    const longitude = optionalNumber(body.longitude);
    const radius = optionalNumber(body.radius);
    if (radius !== null && !Number.isInteger(radius)) throw new AppError('FA548');
    await this.database.withContext((client) =>
      client.query('SELECT app.set_branch_location($1, $2, $3, $4)', [branchId, latitude, longitude, radius]),
    );
    return { latitude, longitude, radius };
  }
}
