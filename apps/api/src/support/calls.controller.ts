import { Body as RequestBody, Controller, Get, HttpCode, Inject, Param, Post, Query, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { SessionGuard } from '../auth/session.guard.js';
import { asBody, requireUuid } from '../common/parse.js';
import { AppError } from '../observability/app-error.js';
import { iceServers } from './ice.js';
import { SupportService } from './support.controller.js';

/** Com a chamada na tela, cada lado consulta de segundo em segundo; várias pessoas saem pelo mesmo IP. */
const POLL = { default: { limit: 6000, ttl: 60_000 } };
const SIGNAL = { default: { limit: 1200, ttl: 60_000 } };
const START = { default: { limit: 30, ttl: 60_000 } };

function afterOf(value?: string): number | null {
  if (value === undefined || value === '') return null;
  if (!/^\d{1,15}$/.test(value)) throw new AppError('FA005');
  return Number(value);
}

function kindOf(value: unknown): string {
  if (value !== 'audio' && value !== 'video') throw new AppError('FA005');
  return value;
}

/** Recado de conexão: o tipo e o conteúdo, que o banco confere e guarda só durante a chamada. */
function signalOf(rawBody: unknown): [string, string] {
  const body = asBody(rawBody);
  if (typeof body.kind !== 'string' || typeof body.payload !== 'string' || body.payload.length > 20_000) throw new AppError('FA005');
  return [body.kind, body.payload];
}

/**
 * Chamadas de áudio e vídeo do suporte. A API só guarda a situação e passa os recados de conexão de
 * um lado para o outro; o áudio e o vídeo vão direto entre os aparelhos. As regras ficam no banco.
 */
class SupportCalls {
  constructor(private readonly support: SupportService, private readonly platform: boolean) {}

  /** A chamada com os servidores de apoio, para quem vai abrir a conexão. */
  private async withServers(call: Promise<unknown>) {
    return { call: await call, iceServers: iceServers() };
  }

  async current() {
    return { call: await this.support.run('SELECT app.support_call_current($1) AS result', [this.platform]) };
  }

  start(conversationId: string | null, rawBody: unknown) {
    const body = asBody(rawBody);
    return this.withServers(this.support.run('SELECT app.start_support_call($1, $2, $3) AS result', [requireUuid(body.id), conversationId, kindOf(body.kind)]));
  }

  state(id: string, after?: string) {
    return this.support.run('SELECT app.support_call_state($1, $2, $3) AS result', [requireUuid(id), this.platform, afterOf(after)]);
  }

  answer(id: string, rawBody: unknown) {
    return this.withServers(
      this.support.run('SELECT app.answer_support_call($1, $2, $3) AS result', [requireUuid(id), this.platform, asBody(rawBody).accept === true]),
    );
  }

  async signal(id: string, rawBody: unknown) {
    const [kind, payload] = signalOf(rawBody);
    const seq = await this.support.run<string>('SELECT app.send_support_call_signal($1, $2, $3, $4) AS result', [requireUuid(id), this.platform, kind, payload]);
    return { seq: Number(seq) };
  }

  async end(id: string) {
    return { call: await this.support.run('SELECT app.end_support_call($1, $2) AS result', [requireUuid(id), this.platform]) };
  }
}

/** Chamadas no app do funcionário: a pessoa liga para quem a atende, ou atende a chamada do suporte. */
@Controller('staff-app/support')
@UseGuards(SessionGuard)
export class StaffSupportCallsController {
  private readonly calls: SupportCalls;

  constructor(@Inject(SupportService) support: SupportService) {
    this.calls = new SupportCalls(support, false);
  }

  /** A chamada tocando ou em andamento (call nulo: nenhuma). */
  @Get('call')
  @Throttle(POLL)
  current() {
    return this.calls.current();
  }

  @Post('calls')
  @HttpCode(200)
  @Throttle(START)
  start(@RequestBody() rawBody: unknown) {
    return this.calls.start(null, rawBody);
  }

  @Get('calls/:id')
  @Throttle(POLL)
  state(@Param('id') id: string, @Query('after') after?: string) {
    return this.calls.state(id, after);
  }

  @Post('calls/:id/answer')
  @HttpCode(200)
  answer(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.calls.answer(id, rawBody);
  }

  @Post('calls/:id/signals')
  @HttpCode(200)
  @Throttle(SIGNAL)
  signal(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.calls.signal(id, rawBody);
  }

  @Post('calls/:id/end')
  @HttpCode(200)
  end(@Param('id') id: string) {
    return this.calls.end(id);
  }
}

/** Chamadas na tela Suporte da Plataforma: o atendente liga para a pessoa da conversa, ou atende. */
@Controller('platform/support')
@UseGuards(SessionGuard)
export class PlatformSupportCallsController {
  private readonly calls: SupportCalls;

  constructor(@Inject(SupportService) support: SupportService) {
    this.calls = new SupportCalls(support, true);
  }

  @Get('call')
  @Throttle(POLL)
  current() {
    return this.calls.current();
  }

  @Post('conversations/:id/calls')
  @HttpCode(200)
  @Throttle(START)
  start(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.calls.start(requireUuid(id), rawBody);
  }

  @Get('calls/:id')
  @Throttle(POLL)
  state(@Param('id') id: string, @Query('after') after?: string) {
    return this.calls.state(id, after);
  }

  @Post('calls/:id/answer')
  @HttpCode(200)
  answer(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.calls.answer(id, rawBody);
  }

  @Post('calls/:id/signals')
  @HttpCode(200)
  @Throttle(SIGNAL)
  signal(@Param('id') id: string, @RequestBody() rawBody: unknown) {
    return this.calls.signal(id, rawBody);
  }

  @Post('calls/:id/end')
  @HttpCode(200)
  end(@Param('id') id: string) {
    return this.calls.end(id);
  }
}
