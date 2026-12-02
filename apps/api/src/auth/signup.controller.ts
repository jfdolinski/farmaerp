import { Body as RequestBody, Controller, Get, HttpCode, Inject, Post, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { asBody, Body } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { SessionGuard } from './session.guard.js';

/** Texto como veio, com um teto de tamanho; quem confere e limpa cada campo é o banco. */
function field(body: Body, name: string, maxLength: number): string {
  const value = body[name];
  if (value === undefined || value === null) return '';
  if (typeof value !== 'string' || value.length > maxLength) throw new AppError('FA005');
  return value;
}

/**
 * Cadastro na tela de entrada ("Cadastre-se"), sem sessão: qualquer pessoa na internet chama. Por
 * isso o limite por endereço é baixo e a resposta é sempre a mesma, seja o CNPJ de um cliente ou não.
 * O e-mail com o link sai depois, pela rotina (SignupMailService).
 */
@Controller()
export class SignupController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post('public/signup')
  @HttpCode(202)
  @Throttle({ default: { limit: 8, ttl: 60_000 } })
  async request(@RequestBody() rawBody: unknown) {
    const body = asBody(rawBody);
    const data = {
      cnpj: field(body, 'cnpj', 30),
      email: field(body, 'email', 300),
      name: field(body, 'name', 300),
      whatsapp: field(body, 'whatsapp', 40),
    };
    await this.database.withContext((client) => client.query('SELECT app.signup_request($1::jsonb)', [JSON.stringify(data)]));
    return { ok: true };
  }

  /** A pessoa abriu o link do e-mail e confirmou. Devolve só o primeiro nome, para a tela agradecer. */
  @Post('public/signup/confirm')
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  async confirm(@RequestBody() rawBody: unknown) {
    const token = field(asBody(rawBody), 'token', 100);
    const result = await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ result: { name: string } }>('SELECT app.signup_confirm($1) AS result', [token]);
      return rows[0].result;
    });
    return { ok: true, name: result.name };
  }

  /**
   * Lista para o administrador da plataforma (o banco confere). Abrir a lista marca os cadastros como
   * vistos por ele; os que eram novos vêm marcados nesta resposta (is_new).
   */
  @Get('platform/signups')
  @UseGuards(SessionGuard)
  list() {
    return this.database.withContext(async (client) => {
      const { rows } = await client.query('SELECT * FROM app.list_signup_requests(500)');
      await client.query('SELECT app.mark_signups_seen()');
      return rows;
    });
  }

  /** Quantos cadastros chegaram desde a última vez que este administrador abriu a lista (aviso do menu). */
  @Get('platform/signups/unseen')
  @UseGuards(SessionGuard)
  async unseen() {
    const count = await this.database.withContext(async (client) => {
      const { rows } = await client.query<{ count: number }>('SELECT app.signup_unseen_count() AS count');
      return rows[0].count;
    });
    return { count };
  }
}
