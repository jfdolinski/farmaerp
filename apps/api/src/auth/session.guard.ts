import {
  CanActivate,
  ExecutionContext,
  Inject,
  Injectable,
  SetMetadata,
} from '@nestjs/common';
import { Reflector } from '@nestjs/core';
import type { Request } from 'express';
import { DatabaseService } from '../database.service.js';
import { AppError } from '../observability/app-error.js';
import { currentContext } from '../observability/request-context.js';
import { hashSessionToken } from './password.js';

export interface SessionUser {
  userId: string;
  name: string;
  email: string | null;
  code: number;
  permissions: string[];
  mustChangePassword: boolean;
  /** Administra a plataforma (cadastra empresas como clientes separados). */
  platformAdmin?: boolean;
  /** Administrador da plataforma só vendo um cliente: userId e permissions são os do administrador do cliente. */
  viewing?: { actorId: string; groupName: string; endsAt: string };
}

export type AuthenticatedRequest = Request & {
  sessionUser?: SessionUser;
  sessionTokenHash?: string;
};

const ALLOW_PENDING_PASSWORD_CHANGE = 'allowPendingPasswordChange';

/** Rotas que funcionam mesmo com a troca de senha pendente. */
export const AllowPendingPasswordChange = () =>
  SetMetadata(ALLOW_PENDING_PASSWORD_CHANGE, true);

const WHILE_VIEWING = 'whileViewing';

/** Rotas que funcionam mesmo vendo um cliente, com o usuário de quem entrou: sair do cliente e da sessão. */
export const AllowWhileViewing = () => SetMetadata(WHILE_VIEWING, true);

/**
 * Autentica pela sessão. O banco é consultado a cada requisição:
 * é isso que faz a revogação e a desativação valerem na hora.
 */
@Injectable()
export class SessionGuard implements CanActivate {
  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(Reflector) private readonly reflector: Reflector,
  ) {}

  async canActivate(context: ExecutionContext): Promise<boolean> {
    const request = context.switchToHttp().getRequest<AuthenticatedRequest>();
    const [scheme, token] = (request.headers.authorization ?? '').split(' ');
    if (scheme?.toLowerCase() !== 'bearer' || !token) {
      throw new AppError('FA402');
    }

    const tokenHash = hashSessionToken(token);
    const user = await this.database.callOnce<SessionUser | null>('app.validate_session', [tokenHash]);
    if (!user) {
      throw new AppError('FA402');
    }

    const requestContext = currentContext();
    // Só vendo um cliente: nenhuma alteração passa daqui, e o banco abre as transações só de leitura.
    const asActor = this.reflector.getAllAndOverride<boolean>(WHILE_VIEWING, [context.getHandler(), context.getClass()]);
    if (user.viewing && !asActor) {
      if (!requestContext || (request.method !== 'GET' && request.method !== 'HEAD')) throw new AppError('FA523');
      requestContext.actorId = user.viewing.actorId;
      requestContext.readOnly = true;
    }
    if (requestContext) {
      requestContext.userId = user.viewing && asActor ? user.viewing.actorId : user.userId;
    }
    request.sessionUser = user;
    request.sessionTokenHash = tokenHash;

    const allowed = this.reflector.getAllAndOverride<boolean>(
      ALLOW_PENDING_PASSWORD_CHANGE,
      [context.getHandler(), context.getClass()],
    );
    if (user.mustChangePassword && !allowed) {
      throw new AppError('FA403');
    }
    return true;
  }
}
