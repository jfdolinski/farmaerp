import { Body as RequestBody, Controller, Get, HttpCode, Inject, Post, Req, UseGuards } from '@nestjs/common';
import { Throttle } from '@nestjs/throttler';
import { createHash, randomBytes } from 'node:crypto';
import type { Request } from 'express';
import { asBody, requireUuid } from '../common/parse.js';
import { DatabaseService } from '../database.service.js';
import { signupLinkBase } from '../mail/signup-mail.service.js';
import { AppError } from '../observability/app-error.js';
import { TerminalGuard } from '../terminals/terminal.guard.js';
import { generateSessionToken, hashSessionToken } from './password.js';

/** Página da retaguarda que troca o código pela sessão. */
export const WEB_ACCESS_PATH = '/entrar-pelo-pdv';
const CODE = /^[A-Za-z0-9_-]{43}$/;

/** Código de acesso novo (256 bits), sorteado com a fonte segura do sistema. */
export const generateWebAccessCode = () => randomBytes(32).toString('base64url');

/** Resumo do código, como o banco guarda. O código em si não é gravado nem vai para o log. */
export function webAccessCodeHash(code: unknown): string {
  if (typeof code !== 'string' || !CODE.test(code)) throw new AppError('FA261');
  return createHash('sha256').update(code).digest('hex');
}

/**
 * Endereço que o PDV abre no navegador. O código vai no fragmento (depois do #): o navegador não o
 * manda ao servidor na abertura da página, então ele não fica em log de acesso nem em proxy.
 */
export function webAccessUrl(base: string, code: string): string {
  return `${base}${WEB_ACCESS_PATH}#${code}`;
}

/**
 * Atalho do PDV para a retaguarda, lado do caixa (só com internet): o terminal pede o endereço de
 * acesso para quem está no caixa. Quem pode, prazo e uso único ficam no banco.
 */
@Controller('terminals/web-access')
@UseGuards(TerminalGuard)
export class TerminalWebAccessController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post()
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  async create(@RequestBody() rawBody: unknown, @Req() request: Request) {
    const userId = requireUuid(asBody(rawBody).userId);
    // O endereço vem só da configuração (WEB_URL): o terminal não escolhe para onde o código vai.
    const base = signupLinkBase();
    if (!base) throw new AppError('FA262');
    const code = generateWebAccessCode();
    const result = await this.database.withContext(async (client) =>
      (await client.query<{ result: { expiresAt: string } }>('SELECT app.create_web_access_link($1, $2, $3) AS result', [
        userId,
        webAccessCodeHash(code),
        request.ip ?? '',
      ])).rows[0].result,
    );
    return { url: webAccessUrl(base, code), expiresAt: result.expiresAt };
  }
}

/**
 * Botão "Retaguarda" do PDV: só o endereço da retaguarda (WEB_URL), sem código de acesso. O PDV o
 * abre no navegador e a pessoa entra com o próprio login.
 */
@Controller('terminals/web-url')
@UseGuards(TerminalGuard)
export class TerminalWebUrlController {
  @Get()
  @Throttle({ default: { limit: 30, ttl: 60_000 } })
  read() {
    const base = signupLinkBase();
    if (!base) throw new AppError('FA262');
    return { url: `${base}/` };
  }
}

/** Troca o código do atalho do PDV por uma sessão da retaguarda. Sem sessão, como o login. */
@Controller('auth/web-access')
export class WebAccessController {
  constructor(@Inject(DatabaseService) private readonly database: DatabaseService) {}

  @Post()
  @HttpCode(200)
  @Throttle({ default: { limit: 10, ttl: 60_000 } })
  async redeem(@RequestBody() rawBody: unknown, @Req() request: Request) {
    const codeHash = webAccessCodeHash(asBody(rawBody).code);
    const token = generateSessionToken();
    const session = await this.database.withContext(async (client) =>
      (await client.query<{ result: { mustChangePassword: boolean } }>('SELECT app.redeem_web_access_link($1, $2, $3) AS result', [
        codeHash,
        hashSessionToken(token),
        request.ip ?? '',
      ])).rows[0].result,
    );
    return { token, mustChangePassword: session.mustChangePassword };
  }
}
