import { Inject, Injectable, NestMiddleware } from '@nestjs/common';
import type { NextFunction, Request, Response } from 'express';
import { DatabaseService } from '../database.service.js';
import { AppLogger } from './app-logger.js';
import {
  type RequestContext,
  resolveTraceId,
  runWithContext,
  TRACE_HEADER,
} from './request-context.js';

/** A partir de quantos milissegundos a requisição entra em Plataforma › Consultas lentas (SLOW_REQUEST_MS; 0 desliga). */
export function slowRequestMs(): number {
  const value = Number(process.env.SLOW_REQUEST_MS ?? 1000);
  return Number.isFinite(value) && value >= 0 ? value : 1000;
}

/**
 * Abre o contexto de rastreio e grava um registro por requisição.
 * Nunca registra corpo nem query string, que podem trazer dados pessoais.
 */
@Injectable()
export class TraceMiddleware implements NestMiddleware {
  constructor(
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(DatabaseService) private readonly database: DatabaseService,
  ) {}

  /**
   * Conta a requisição lenta do cliente, pelo modelo da rota (nunca o endereço chamado nem quem chamou).
   * Falha ao contar não aparece para ninguém: vai só para o log.
   */
  private countSlow(method: string, route: string, durationMs: number, context: RequestContext): void {
    const limit = slowRequestMs();
    if (limit === 0 || durationMs < limit) return;
    // Sem cliente identificado não há de quem contar; o administrador da plataforma dentro de um cliente não conta.
    if ((!context.userId && !context.terminalId) || context.actorId || context.readOnly) return;
    const path = route.startsWith('/') ? route : `/${route}`;
    this.database
      .withContext((client) => client.query('SELECT app.record_slow_request($1, $2, $3)', [method, path, Math.round(durationMs)]))
      .catch((error: unknown) => {
        this.logger.pino.warn({ route: path, error_name: error instanceof Error ? error.name : 'erro' }, 'requisição lenta não contada');
      });
  }

  use(req: Request, res: Response, next: NextFunction): void {
    const traceId = resolveTraceId(req.headers[TRACE_HEADER]);
    const startedAt = process.hrtime.bigint();
    res.setHeader(TRACE_HEADER, traceId);

    const context: RequestContext = { traceId };
    runWithContext(context, () => {
      res.once('finish', () => {
        runWithContext(context, () => {
          const route = (req.route as { path?: unknown } | undefined)?.path;
          const durationMs = Number(process.hrtime.bigint() - startedAt) / 1_000_000;
          if (typeof route === 'string') this.countSlow(req.method, route, durationMs, context);
          this.logger.pino.info(
            {
              method: req.method,
              route: typeof route === 'string' ? route : '(sem rota)',
              status: res.statusCode,
              duration_ms: durationMs,
              error_code: (res.locals as { errorCode?: string }).errorCode,
            },
            'requisição concluída',
          );
        });
      });
      next();
    });
  }
}
