import { Injectable, Logger, OnModuleDestroy } from '@nestjs/common';
import pg from 'pg';
import { beginStatement, idleTransactionTimeoutMs, poolMax, statementTimeoutMs } from './database-settings.js';
import { currentContext } from './observability/request-context.js';

export type DbClient = Pick<pg.PoolClient, 'query'>;

@Injectable()
export class DatabaseService implements OnModuleDestroy {
  private readonly logger = new Logger(DatabaseService.name);

  // Sempre conecta como farmaerp_app, que está sujeito à Row Level Security.
  private readonly pool = new pg.Pool({
    host: process.env.DB_HOST ?? '127.0.0.1',
    port: Number(process.env.DB_PORT ?? 5432),
    database: process.env.DB_NAME ?? 'farmaerp',
    user: 'farmaerp_app',
    password: process.env.FARMAERP_APP_PASSWORD,
    connectionTimeoutMillis: 3000,
    max: poolMax(),
    // Sem JIT: as consultas das telas são curtas, mas o custo estimado delas é alto (funções em
    // junções) e o PostgreSQL gastava até 1,3 s compilando cada uma antes de rodar em milissegundos
    // (medição da entrada de mercadoria, 26/12/2026). DB_JIT=on volta ao padrão do servidor.
    ...(process.env.DB_JIT === 'on' ? {} : { options: '-c jit=off' }),
    // Transação aberta e parada não segura a conexão para sempre.
    idle_in_transaction_session_timeout: idleTransactionTimeoutMs() || undefined,
  });
  private readonly requestTimeoutMs = statementTimeoutMs();

  constructor() {
    // Sem este tratamento, a queda de uma conexão ociosa encerraria a API inteira.
    this.pool.on('error', (error) => {
      this.logger.error('Conexão ociosa com o banco foi perdida', error);
    });
  }

  async ping(): Promise<void> {
    await this.pool.query('SELECT 1');
  }

  /**
   * Executa uma transação com o usuário e o ID de rastreio da requisição.
   * O contexto usa set_config local, que termina com a transação: é seguro com pool.
   * Sem usuário autenticado, a RLS não libera nenhuma linha.
   */
  async withContext<T>(
    fn: (client: DbClient) => Promise<T>,
    options: { userId?: string; worker?: string; background?: boolean } = {},
  ): Promise<T> {
    const client = await this.pool.connect();
    let releaseError: Error | undefined;
    try {
      await client.query(this.begin(options));
      const result = await fn(client);
      await client.query('COMMIT');
      return result;
    } catch (error) {
      try {
        await client.query('ROLLBACK');
      } catch (rollbackError) {
        // Conexão quebrada não pode voltar para o pool.
        releaseError = rollbackError as Error;
      }
      throw error;
    } finally {
      client.release(releaseError);
    }
  }

  /**
   * Chama uma função do banco que devolve um valor só, na sua própria transação com o contexto da
   * requisição, numa ida só ao banco (abrir, definir o contexto, chamar e confirmar iam em três).
   * É para o que roda em toda requisição antes do trabalho dela: conferir a sessão e o terminal.
   * Num comando com várias instruções não há parâmetros, então cada argumento entra como literal escapado.
   */
  async callOnce<T>(functionName: string, args: string[]): Promise<T> {
    if (!/^app\.[a-z_]+$/.test(functionName)) throw new Error(`Função inválida: ${functionName}`);
    const call = `SELECT ${functionName}(${args.map((arg) => pg.escapeLiteral(arg)).join(', ')}) AS result`;
    const client = await this.pool.connect();
    let releaseError: Error | undefined;
    try {
      // Resultados na ordem das instruções: BEGIN, contexto, chamada, COMMIT.
      const results = (await client.query(`${this.begin({})}; ${call}; COMMIT`)) as unknown as pg.QueryResult<{ result: T }>[];
      return results[2].rows[0].result;
    } catch (error) {
      // Falhou no meio: a transação ficou aberta e precisa ser desfeita antes de devolver a conexão.
      try {
        await client.query('ROLLBACK');
      } catch (rollbackError) {
        releaseError = rollbackError as Error;
      }
      throw error;
    } finally {
      client.release(releaseError);
    }
  }

  /** Comando que abre a transação já com o contexto da requisição (ou da rotina de fundo). */
  private begin(options: { userId?: string; worker?: string; background?: boolean }): string {
    const context = currentContext();
    // A rotina de fundo roda sem usuário: o contexto dela libera só as funções feitas para ela.
    const worker = options.worker ?? '';
    return beginStatement({
      userId: worker ? '' : (options.userId ?? context?.userId ?? ''),
      traceId: context?.traceId ?? '',
      terminalId: context?.terminalId ?? '',
      worker,
      environment: process.env.APP_ENV ?? '',
      readOnly: context?.readOnly === true,
      // Só as requisições têm limite de tempo por consulta; as rotinas de fundo e o trabalho pedido por
      // um usuário que segue em segundo plano ("background") demoram de propósito.
      statementTimeoutMs: worker || options.background ? 0 : this.requestTimeoutMs,
    });
  }

  async onModuleDestroy(): Promise<void> {
    await this.pool.end();
  }
}
