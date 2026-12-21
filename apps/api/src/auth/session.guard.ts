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
  /**
   * Administrador da plataforma dentro de um cliente. Só vendo: userId é o do administrador do cliente.
   * Para alterar (canChange): userId é o do usuário dele naquele cliente, e o histórico mostra o nome dele.
   */
  viewing?: { actorId: string; groupName: string; endsAt: string; canChange: boolean };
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

const CLIENT_ONLY = 'clientOnly';

/**
 * Notas fiscais e senha: só o próprio cliente, nunca a plataforma dentro dele (o banco também recusa as notas).
 * A exceção é o reenvio da nota, ao caixa ou à Sefaz, um ou vários: essas rotas ficam sem esta marca, e o banco
 * só deixa passar o reenvio (app.block_platform_fiscal), com a entrada para alterar aberta.
 */
export const ClientOnly = () => SetMetadata(CLIENT_ONLY, true);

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
      const reads = request.method === 'GET' || request.method === 'HEAD';
      if (!requestContext || (!user.viewing.canChange && !reads)) throw new AppError('FA523');
      if (this.reflector.getAllAndOverride<boolean>(CLIENT_ONLY, [context.getHandler(), context.getClass()])) {
        throw new AppError('FA529');
      }
      requestContext.actorId = user.viewing.actorId;
      requestContext.readOnly = !user.viewing.canChange;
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
