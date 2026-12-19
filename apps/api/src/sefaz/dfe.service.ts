import { getError } from '@farmaerp/error-catalog';
import { Inject, Injectable, OnApplicationBootstrap, OnModuleDestroy } from '@nestjs/common';
import { v7 as uuidv7 } from 'uuid';
import { DatabaseService, DbClient } from '../database.service.js';
import { open } from '../fiscal/secret-box.js';
import { AppError } from '../observability/app-error.js';
import { AppLogger } from '../observability/app-logger.js';
import { runWithContext } from '../observability/request-context.js';
import { readAuthorizedNfe, sha256 } from '../purchases/nfe-xml.js';
import {
  awarenessEnvelope,
  CANCELLATION_EVENT,
  confirmationEnvelope,
  CORRECTION_EVENT,
  DIST_ACTION,
  DistDocument,
  DistResult,
  distributionEnvelope,
  EVENT_ACTION,
  parseDistribution,
  parseEventResponse,
  pemFromPfx,
  readCorrectionEvent,
  readEvent,
  readSummary,
} from './dfe.js';
import {
  NFSE_BATCH_SIZE,
  NfseDocument,
  nfseDistributionUrl,
  parseNfseDistribution,
  readServiceEvent,
  readServiceInvoice,
} from './nfse.js';
import { dfeEndpoints, dfeEnvironment, UF_CODES } from './sefaz-config.js';
import { ClientCertificate, httpsCall, postSoap } from './soap.js';
import { countRoutine, failRoutine, RoutineLog } from '../routines/routine-log.js';

const TICK_MS = 60_000;
/** Busca pela chave que só achou o resumo: a Sefaz libera o XML completo um tempo depois da ciência. */
export const SUMMARY_ONLY = 'A Sefaz já tem a nota, mas ainda não liberou o XML completo.';
/** A consulta da chave trouxe documentos (eventos), mas nem o resumo nem a nota. */
export const EVENTS_ONLY = 'A Sefaz devolveu só eventos da nota, sem o XML completo.';

/**
 * O que a consulta da chave trouxe quando a nota completa não entrou, em texto para a tela:
 * só o resumo, só eventos, ou a resposta da própria Sefaz (com o código dela).
 */
export function queryAnswer(distribution: Pick<DistResult, 'status' | 'message' | 'documents'>): string {
  if (distribution.status !== '138') {
    return `${distribution.message || 'A Sefaz não liberou esta nota.'} (código ${distribution.status})`;
  }
  return distribution.documents.some((document) => document.schema.startsWith('resNFe')) ? SUMMARY_ONLY : EVENTS_ONLY;
}

// Uma rodada busca até 10 páginas (500 documentos) por filial; o resto fica para o minuto seguinte.
const MAX_PAGES = 10;
// A Sefaz pede uma hora entre as buscas sem documentos; a folga cobre a diferença de relógio.
const HOUR = 62;
// Pausa entre chamadas seguidas ao ADN, como fazem os clientes conhecidos da API.
const ADN_PAUSE_MS = 1000;
const pause = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

interface SealedCertificate {
  company_id: string;
  encrypted_pfx: Buffer;
  encrypted_password: Buffer;
}

interface ClaimedBranch extends SealedCertificate {
  branch_id: string;
  cnpj: string;
  state: string | null;
  last_nsu: string;
}

interface ClaimedNfseBranch extends SealedCertificate {
  branch_id: string;
  cnpj: string;
  last_nsu: string;
}

interface ClaimedQuery extends SealedCertificate {
  branch_id: string;
  cnpj: string;
  state: string | null;
  access_key: string;
  kind: 'confirm' | 'xml';
}

interface ClaimedAwareness extends SealedCertificate {
  summary_id: string;
  branch_id: string;
  cnpj: string;
  access_key: string;
}

interface ClaimedConfirmation extends SealedCertificate {
  confirmation_id: string;
  branch_id: string;
  cnpj: string;
  access_key: string;
}

interface ClaimedKeyRequest extends SealedCertificate {
  request_id: string;
  branch_id: string;
  cnpj: string;
  state: string | null;
  access_key: string;
  needs_awareness: boolean;
}

/** Abre o certificado guardado só na memória e só para a chamada. */
function certificateOf(row: SealedCertificate): ClientCertificate {
  const context = `certificate:${row.company_id}`;
  return {
    pfx: open(row.encrypted_pfx, context),
    passphrase: open(row.encrypted_password, context).toString('utf8'),
  };
}

/** A nota completa (procNFe) veio na resposta, mas não pôde ser aberta. */
const unopenedInvoice = (result: Pick<DistResult, 'skipped'>) => result.skipped.some((skipped) => skipped.schema.startsWith('procNFe'));

const codeOf = (error: unknown) => (error instanceof AppError ? error.code : 'FA944');
/** Código do catálogo de um erro da API ou do banco; nenhum quando é falha de rede ou da Sefaz. */
const catalogCodeOf = (error: unknown): string | null => {
  const code = error instanceof AppError ? error.code : (error as { code?: unknown } | null)?.code;
  return typeof code === 'string' && /^FA[0-9]{3}$/.test(code) ? code : null;
};

const NETWORK_CODES = /^(ETIMEDOUT|ECONNREFUSED|ECONNRESET|ENOTFOUND|EAI_AGAIN|EHOSTUNREACH|ENETUNREACH|EPIPE)$/;

/**
 * Motivo da falha da busca em texto para a tela, sem dado pessoal: só o tipo da falha e o código
 * técnico (HTTP, rede ou TLS). Erro do catálogo que não é o FA944 já tem a própria mensagem.
 */
export function failureReason(error: unknown): string | null {
  if (error instanceof AppError) {
    if (error.code !== 'FA944') return null;
    const cause = error.cause instanceof Error ? error.cause.message : '';
    const http = /^HTTP ([0-9]{3})$/.exec(cause)?.[1];
    if (http === '403') return 'A Sefaz recusou o acesso (HTTP 403). Confira se o certificado digital é o do CNPJ da filial.';
    if (http) return `A Sefaz respondeu com erro (HTTP ${http}).`;
    if (cause === 'tempo esgotado') return 'A Sefaz não respondeu em 30 segundos. Ela pode estar fora do ar ou bloqueando o endereço do servidor.';
    const code = /^conexão: ([A-Z0-9_]{3,60})$/.exec(cause)?.[1];
    if (code && NETWORK_CODES.test(code)) {
      return `O servidor não conseguiu conectar à Sefaz (${code}). Ela pode estar fora do ar ou bloqueando o endereço do servidor.`;
    }
    if (code) return `A conexão segura com a Sefaz falhou (${code}).`;
    return 'A comunicação com a Sefaz falhou.';
  }
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === 'string' && /^[A-Z0-9_]{3,60}$/.test(code)
    ? `O sistema não conseguiu preparar ou tratar a busca (${code}).`
    : 'O sistema não conseguiu preparar ou tratar a busca.';
}

/**
 * Download automático das NF-e de compra (NFeDistribuicaoDFe) e ciência da operação.
 * A cada minuto busca as filiais ligadas que já podem buscar e consulta as chaves pendentes.
 * A espera de uma hora da Sefaz e a reserva de cada filial ficam no banco, então várias instâncias
 * da API podem rodar ao mesmo tempo sem repetir consulta.
 */
@Injectable()
export class DfeService implements OnApplicationBootstrap, OnModuleDestroy {
  private timer: NodeJS.Timeout | undefined;
  private running = false;

  constructor(
    @Inject(DatabaseService) private readonly database: DatabaseService,
    @Inject(AppLogger) private readonly logger: AppLogger,
    @Inject(RoutineLog) private readonly routines: RoutineLog,
  ) {}

  onApplicationBootstrap(): void {
    if (process.env.DFE_WORKER === 'off') return;
    this.timer = setInterval(() => void this.routines.track('dfe', () => this.tick()), TICK_MS);
    this.timer.unref();
  }

  onModuleDestroy(): void {
    if (this.timer) clearInterval(this.timer);
  }

  /** Uma rodada completa. Nunca lança: o erro de uma filial não para as outras. */
  async tick(): Promise<void> {
    if (this.running) return;
    this.running = true;
    try {
      await runWithContext({ traceId: uuidv7() }, async () => {
        await this.syncBranches();
        await this.runAutoAwareness();
        await this.runConfirmations();
        await this.runQueries();
        await this.runKeyRequests();
        await this.syncServiceInvoices();
      });
    } catch (error) {
      this.logger.pino.error({ context: 'DfeService', err: error }, 'rodada do download falhou');
      failRoutine(error);
    } finally {
      this.running = false;
    }
  }

  private worker<T>(fn: (client: DbClient) => Promise<T>): Promise<T> {
    return this.database.withContext(fn, { worker: 'dfe' });
  }

  async syncBranches(): Promise<void> {
    const branches = await this.worker(async (client) =>
      (await client.query<ClaimedBranch>('SELECT * FROM app.dfe_claim_branches(10, $1::smallint)', [dfeEnvironment()])).rows,
    );
    for (const branch of branches) {
      await this.syncBranch(branch);
    }
  }

  private async syncBranch(branch: ClaimedBranch): Promise<void> {
    const finish = (result: Record<string, unknown>) =>
      this.worker((client) => client.query('SELECT app.dfe_finish_branch($1, $2::jsonb)', [branch.branch_id, JSON.stringify(result)]));
    const ufCode = UF_CODES[branch.state ?? ''];
    if (!ufCode) {
      await finish({ error: 'FA947', message: 'A filial está sem estado cadastrado.', waitMinutes: HOUR });
      return;
    }
    let lastNsu = branch.last_nsu;
    try {
      const certificate = certificateOf(branch);
      const endpoints = dfeEndpoints();
      for (let page = 0; page < MAX_PAGES; page += 1) {
        const response = await postSoap(
          endpoints.distribution,
          DIST_ACTION,
          distributionEnvelope({ environment: dfeEnvironment(), ufCode, cnpj: branch.cnpj, lastNsu }),
          certificate,
          endpoints.ca,
        );
        const result = parseDistribution(response);
        this.logSkipped(branch.branch_id, result);
        await this.handleDocuments(branch.branch_id, result.documents);
        const base = { status: result.status, message: result.message, ultNsu: result.lastNsu ?? lastNsu, maxNsu: result.maxNsu };
        // 138: chegou documento. Continua enquanto houver mais; acabando, espera a hora que a Sefaz pede.
        if (result.status === '138' && result.lastNsu && result.maxNsu && result.lastNsu < result.maxNsu) {
          lastNsu = result.lastNsu;
          continue;
        }
        if (result.status === '138' || result.status === '137' || result.status === '656') {
          await finish({ ...base, waitMinutes: HOUR });
        } else {
          await finish({ ...base, error: 'FA944', waitMinutes: HOUR });
        }
        return;
      }
      // Ainda há documentos: volta no próximo minuto.
      await finish({ status: '138', message: 'Documentos localizados', ultNsu: lastNsu, waitMinutes: 1 });
    } catch (error) {
      this.logger.pino.warn({ context: 'DfeService', branchId: branch.branch_id, err: error }, 'download da filial falhou');
      countRoutine({ failed: 1 });
      await finish({ ultNsu: lastNsu, error: codeOf(error), message: failureReason(error), waitMinutes: 15 }).catch(() => undefined);
    }
  }

  /**
   * Cada documento em transação própria: um com problema não derruba os outros.
   * Devolve o erro da nota completa (procNFe) que não entrou, para a busca pela chave contar.
   */
  private async handleDocuments(branchId: string, documents: DistDocument[]): Promise<unknown> {
    let invoiceError: unknown = null;
    countRoutine({ read: documents.length, changed: documents.length });
    for (const document of documents) {
      try {
        await this.worker(async (client) => {
          const summary = document.schema.startsWith('resNFe') ? readSummary(document.xml) : null;
          const event = document.schema.startsWith('resEvento') || document.schema.startsWith('procEventoNFe') ? readEvent(document.xml) : null;
          const key = summary?.accessKey ?? event?.accessKey ?? /<chNFe>([0-9A-Z]{44})<\/chNFe>/.exec(document.xml)?.[1] ?? null;
          await client.query('SELECT app.dfe_store_document($1, $2, $3, $4, $5)', [
            branchId, document.nsu, document.schema, key, document.xml,
          ]);
        });
        // Processar de novo é inofensivo (resumo, importação e cancelamento conferem o que já existe),
        // e a consulta por chave pode devolver um documento que já tinha chegado pelo NSU.
        await this.processDocument(branchId, document);
      } catch (error) {
        if (document.schema.startsWith('procNFe')) invoiceError = error;
        this.logger.pino.warn({ context: 'DfeService', branchId, nsu: document.nsu, schema: document.schema, err: error }, 'documento da Sefaz não processado');
      }
    }
    return invoiceError;
  }

  private async processDocument(branchId: string, document: DistDocument): Promise<void> {
    if (document.schema.startsWith('resNFe')) {
      const summary = readSummary(document.xml);
      if (!summary) throw new AppError('FA931', { cause: new Error('resumo inválido') });
      await this.worker((client) => client.query('SELECT app.dfe_record_summary($1, $2::jsonb)', [branchId, JSON.stringify(summary)]));
    } else if (document.schema.startsWith('procNFe')) {
      // Os dados completos e as duplicatas ficam para a rotina que lê as notas guardadas.
      const { detail: _detail, ...data } = readAuthorizedNfe(document.xml);
      if (data.environment !== dfeEnvironment()) throw new AppError('FA928');
      await this.worker((client) =>
        client.query('SELECT app.dfe_import_invoice($1, $2::jsonb, $3, $4, $5)', [
          branchId, JSON.stringify(data), document.xml, sha256(document.xml), dfeEnvironment() === 1,
        ]),
      );
    } else if (document.schema.startsWith('resEvento') || document.schema.startsWith('procEventoNFe')) {
      const event = readEvent(document.xml);
      if (event?.type === CANCELLATION_EVENT) {
        await this.worker((client) => client.query('SELECT app.dfe_record_cancellation($1, $2)', [branchId, event.accessKey]));
      }
      // Carta de correção do fornecedor: fica guardada e a pendência da nota fica recebida.
      const correction = event?.type === CORRECTION_EVENT ? readCorrectionEvent(document.xml) : null;
      if (correction) {
        await this.worker((client) => client.query('SELECT app.dfe_record_correction($1, $2::jsonb, $3)', [branchId, JSON.stringify(correction), document.xml]));
      }
    }
  }

  /**
   * Ciência automática das filiais que ligaram a opção: a mesma manifestação da tela, dada pela
   * rotina em cada resumo novo. Recusa da Sefaz fica no resumo; falha de rede tenta de novo depois.
   */
  async runAutoAwareness(): Promise<void> {
    const summaries = await this.worker(async (client) =>
      (await client.query<ClaimedAwareness>('SELECT * FROM app.dfe_claim_awareness($1::smallint, 10)', [dfeEnvironment()])).rows,
    );
    const endpoints = dfeEndpoints();
    for (const summary of summaries) {
      try {
        const certificate = certificateOf(summary);
        const response = await postSoap(
          endpoints.event,
          EVENT_ACTION,
          awarenessEnvelope(
            { environment: dfeEnvironment(), cnpj: summary.cnpj, accessKey: summary.access_key },
            pemFromPfx(certificate.pfx, certificate.passphrase),
          ),
          certificate,
          endpoints.ca,
        );
        const result = parseEventResponse(response);
        await this.worker((client) =>
          client.query('SELECT app.dfe_awareness_result($1, $2, $3, $4)', [
            summary.summary_id, result.registered, result.protocol, result.registered ? null : result.message || `cStat ${result.status}`,
          ]),
        );
      } catch (error) {
        this.logger.pino.warn({ context: 'DfeService', branchId: summary.branch_id, err: error }, 'ciência automática falhou');
        // O motivo vai para a tela (sem dado pessoal); a rotina tenta de novo na hora seguinte.
        const reason = failureReason(error) ?? getError(codeOf(error)).message;
        await this.worker((client) => client.query('SELECT app.dfe_awareness_failure($1, $2)', [summary.summary_id, reason])).catch(() => undefined);
      }
    }
  }

  /**
   * Confirmação da Operação das notas na fila: as conferidas nas filiais que ligaram a opção e as
   * pedidas na tela que a Sefaz não respondeu. Recusa fica na nota; falha de rede tenta depois.
   */
  async runConfirmations(): Promise<void> {
    const confirmations = await this.worker(async (client) =>
      (await client.query<ClaimedConfirmation>('SELECT * FROM app.dfe_claim_confirmations($1::smallint, 10)', [dfeEnvironment()])).rows,
    );
    const endpoints = dfeEndpoints();
    for (const confirmation of confirmations) {
      try {
        const certificate = certificateOf(confirmation);
        const response = await postSoap(
          endpoints.event,
          EVENT_ACTION,
          confirmationEnvelope(
            { environment: dfeEnvironment(), cnpj: confirmation.cnpj, accessKey: confirmation.access_key },
            pemFromPfx(certificate.pfx, certificate.passphrase),
          ),
          certificate,
          endpoints.ca,
        );
        const result = parseEventResponse(response);
        await this.worker((client) =>
          client.query('SELECT app.dfe_confirmation_result($1, $2, $3, $4)', [
            confirmation.confirmation_id, result.registered, result.protocol, result.registered ? null : result.message || `cStat ${result.status}`,
          ]),
        );
      } catch (error) {
        this.logger.pino.warn({ context: 'DfeService', branchId: confirmation.branch_id, err: error }, 'confirmação da operação falhou');
      }
    }
  }

  /** Consulta pela chave: confirmação das notas importadas à mão e XML das que tiveram ciência. */
  async runQueries(): Promise<void> {
    const queries = await this.worker(async (client) =>
      (await client.query<ClaimedQuery>('SELECT * FROM app.dfe_claim_queries($1::smallint, 10)', [dfeEnvironment()])).rows,
    );
    const endpoints = dfeEndpoints();
    for (const query of queries) {
      const ufCode = UF_CODES[query.state ?? ''];
      if (!ufCode) continue;
      const summaryAnswer = (message: string | null) =>
        this.worker((client) => client.query('SELECT app.dfe_summary_query_result($1, $2, $3)', [query.branch_id, query.access_key, message]));
      try {
        const response = await postSoap(
          endpoints.distribution,
          DIST_ACTION,
          distributionEnvelope({ environment: dfeEnvironment(), ufCode, cnpj: query.cnpj, accessKey: query.access_key }),
          certificateOf(query),
          endpoints.ca,
        );
        const result = parseDistribution(response);
        this.logSkipped(query.branch_id, result);
        let failure: unknown = null;
        if (result.status === '138' && result.documents.length > 0) {
          failure = await this.handleDocuments(query.branch_id, result.documents);
        } else {
          await this.worker((client) =>
            client.query('SELECT app.dfe_record_query_failure($1, $2, $3, $4)', [query.branch_id, query.access_key, result.status, result.message]),
          );
        }
        if (query.kind === 'xml') {
          // A nota que não chegou mostra na tela o que a Sefaz respondeu nesta consulta.
          const arrived = result.documents.some((document) => document.schema.startsWith('procNFe'));
          let answer: string | null = null;
          if (arrived && failure) answer = getError(catalogCodeOf(failure) ?? 'FA930').message;
          else if (!arrived && unopenedInvoice(result)) answer = getError('FA342').message;
          else if (!arrived) answer = queryAnswer(result);
          await summaryAnswer(answer);
        }
      } catch (error) {
        this.logger.pino.warn({ context: 'DfeService', branchId: query.branch_id, err: error }, 'consulta por chave falhou');
        if (query.kind === 'xml') await summaryAnswer(failureReason(error) ?? getError(codeOf(error)).message).catch(() => undefined);
      }
    }
  }

  /** Documento que a Sefaz mandou e o sistema não abriu: só NSU, esquema e motivo vão para o log. */
  private logSkipped(branchId: string, result: DistResult): void {
    for (const skipped of result.skipped) {
      this.logger.pino.warn(
        { context: 'DfeService', branchId, nsu: skipped.nsu, schema: skipped.schema, reason: skipped.reason },
        'documento da Sefaz ignorado',
      );
    }
  }

  /** Põe a busca pela chave na rodada já, sem esperar o próximo minuto (fora dos testes). */
  kickKeyRequests(): void {
    if (process.env.DFE_WORKER === 'off') return;
    setImmediate(() => {
      if (this.running) return;
      this.running = true;
      void runWithContext({ traceId: uuidv7() }, () => this.runKeyRequests())
        .catch((error: unknown) => this.logger.pino.error({ context: 'DfeService', err: error }, 'busca pela chave falhou'))
        .finally(() => {
          this.running = false;
        });
    });
  }

  /**
   * Busca pela chave pedida na retaguarda: a ciência da operação (só na primeira vez) e a consulta
   * da chave. O XML completo que chega entra pela rotina de sempre e fecha o pedido no banco.
   */
  async runKeyRequests(): Promise<void> {
    const requests = await this.worker(async (client) =>
      (await client.query<ClaimedKeyRequest>('SELECT * FROM app.dfe_claim_key_requests(10)')).rows,
    );
    for (const request of requests) {
      await this.runKeyRequest(request);
    }
  }

  private async runKeyRequest(request: ClaimedKeyRequest): Promise<void> {
    const result = (status: string | null, message: string | null) =>
      this.worker((client) => client.query('SELECT app.dfe_key_result($1, $2, $3)', [request.request_id, status, message]));
    const ufCode = UF_CODES[request.state ?? ''];
    if (!ufCode) {
      await result('FA947', getError('FA947').message);
      return;
    }
    try {
      const certificate = certificateOf(request);
      const endpoints = dfeEndpoints();
      if (request.needs_awareness) {
        const response = await postSoap(
          endpoints.event,
          EVENT_ACTION,
          awarenessEnvelope(
            { environment: dfeEnvironment(), cnpj: request.cnpj, accessKey: request.access_key },
            pemFromPfx(certificate.pfx, certificate.passphrase),
          ),
          certificate,
          endpoints.ca,
        );
        const awareness = parseEventResponse(response);
        if (!awareness.registered) {
          await result(awareness.status || null, awareness.message || null);
          return;
        }
        await this.worker((client) => client.query('SELECT app.dfe_key_awareness($1, $2)', [request.request_id, awareness.protocol]));
      }
      const response = await postSoap(
        endpoints.distribution,
        DIST_ACTION,
        distributionEnvelope({ environment: dfeEnvironment(), ufCode, cnpj: request.cnpj, accessKey: request.access_key }),
        certificate,
        endpoints.ca,
      );
      const distribution = parseDistribution(response);
      this.logSkipped(request.branch_id, distribution);
      const failure = distribution.status === '138' ? await this.handleDocuments(request.branch_id, distribution.documents) : null;
      const arrived = distribution.documents.some((document) => document.schema.startsWith('procNFe'));
      // Resumo de nota cancelada ou denegada: o XML nunca vai ser liberado.
      const closed = distribution.documents.some(
        (document) => document.schema.startsWith('resNFe') && (readSummary(document.xml)?.situation ?? 1) !== 1,
      );
      if (arrived && failure) {
        // O XML chegou e não entrou (ex.: nota de outra rede ou do ambiente de teste): a busca para.
        const code = catalogCodeOf(failure) ?? 'FA930';
        await result(code, getError(code).message);
      } else if (!arrived && closed) {
        await result('FA648', getError('FA648').message);
      } else if (!arrived && unopenedInvoice(distribution)) {
        // A nota completa veio e não abriu (grande demais ou corrompida): esperar não resolve.
        await result('FA342', getError('FA342').message);
      } else if (!arrived) {
        // Só o resumo ou só eventos (138), nada ainda (137) ou recusa da Sefaz: o banco decide se
        // espera ou encerra. O "documento localizado" do 138 não vai para a tela, que ainda mostra a
        // busca: no lugar vai o que de fato veio (e a falha de uma tentativa anterior some).
        await result(distribution.status, distribution.status === '138' ? queryAnswer(distribution) : distribution.message || null);
      }
    } catch (error) {
      this.logger.pino.warn({ context: 'DfeService', branchId: request.branch_id, err: error }, 'busca pela chave falhou');
      // O motivo vai para a tela; a busca continua tentando.
      await result(null, failureReason(error)).catch(() => undefined);
    }
  }

  /** NFS-e pelo Ambiente de Dados Nacional: mesma chave, mesma rotina, NSU próprio. */
  async syncServiceInvoices(): Promise<void> {
    const branches = await this.worker(async (client) =>
      (await client.query<ClaimedNfseBranch>('SELECT * FROM app.dfe_claim_nfse_branches(10)')).rows,
    );
    for (const branch of branches) {
      await this.syncServiceBranch(branch);
    }
  }

  private async syncServiceBranch(branch: ClaimedNfseBranch): Promise<void> {
    const finish = (result: Record<string, unknown>) =>
      this.worker((client) => client.query('SELECT app.dfe_finish_nfse_branch($1, $2::jsonb)', [branch.branch_id, JSON.stringify(result)]));
    let lastNsu = branch.last_nsu;
    try {
      const certificate = certificateOf(branch);
      const endpoints = dfeEndpoints();
      for (let page = 0; page < MAX_PAGES; page += 1) {
        if (page > 0) await pause(ADN_PAUSE_MS);
        const response = await httpsCall(
          nfseDistributionUrl(endpoints.nfse, lastNsu, branch.cnpj),
          { method: 'GET', headers: { Accept: 'application/json' } },
          certificate,
          endpoints.ca,
        );
        const result = parseNfseDistribution(response.status, response.body);
        for (const skipped of result.skipped) {
          this.logger.pino.warn({ context: 'DfeService', branchId: branch.branch_id, nsu: skipped.nsu, reason: skipped.reason }, 'documento do ADN ignorado');
        }
        if (result.rejected) {
          await finish({ status: result.status, message: result.message, lastNsu, error: 'FA948', waitMinutes: HOUR });
          return;
        }
        await this.handleServiceDocuments(branch.branch_id, result.documents);
        const advanced = result.lastNsu !== null && result.lastNsu > lastNsu;
        if (advanced) lastNsu = result.lastNsu as string;
        // Lote cheio: pode haver mais. Lote menor, vazio ou sem avanço: acabou, volta em uma hora.
        if (advanced && result.documents.length + result.skipped.length >= NFSE_BATCH_SIZE) continue;
        await finish({ status: result.status, message: result.message, lastNsu, waitMinutes: HOUR });
        return;
      }
      await finish({ status: 'DOCUMENTOS_LOCALIZADOS', message: null, lastNsu, waitMinutes: 1 });
    } catch (error) {
      this.logger.pino.warn({ context: 'DfeService', branchId: branch.branch_id, err: error }, 'download de NFS-e da filial falhou');
      await finish({ lastNsu, error: codeOf(error), message: null, waitMinutes: 15 }).catch(() => undefined);
    }
  }

  /** Cada documento em transação própria; processar de novo é inofensivo. */
  private async handleServiceDocuments(branchId: string, documents: NfseDocument[]): Promise<void> {
    for (const document of documents) {
      try {
        const documentId = await this.worker(async (client) => {
          const { rows } = await client.query<{ id: string }>(
            'SELECT app.dfe_store_nfse_document($1, $2, $3, $4, $5) AS id',
            [branchId, document.nsu, document.type, document.accessKey, document.xml],
          );
          return rows[0].id;
        });
        if (document.type === 'NFSE') {
          const data = readServiceInvoice(document.xml);
          await this.worker((client) =>
            client.query('SELECT app.nfse_record_invoice($1, $2, $3::jsonb)', [branchId, documentId, JSON.stringify(data)]),
          );
        } else if (document.type === 'EVENTO') {
          const event = readServiceEvent(document.xml, document.accessKey);
          if (event && event.kind !== 'other') {
            await this.worker((client) =>
              client.query('SELECT app.nfse_record_event($1, $2, $3, $4)', [branchId, event.accessKey, event.kind, event.substituteKey]),
            );
          }
        }
      } catch (error) {
        this.logger.pino.warn({ context: 'DfeService', branchId, nsu: document.nsu, type: document.type, err: error }, 'documento do ADN não processado');
      }
    }
  }

  /** Ciência da operação pedida na tela. Duas transações curtas, com a Sefaz no meio. */
  async giveAwareness(summaryId: string): Promise<{ protocol: string | null }> {
    const target = await this.database.withContext(async (client) => {
      const { rows } = await client.query<SealedCertificate & { access_key: string; cnpj: string; state: string | null }>(
        'SELECT * FROM app.awareness_target($1)',
        [summaryId],
      );
      return rows[0];
    });
    const certificate = certificateOf(target);
    const endpoints = dfeEndpoints();
    const response = await postSoap(
      endpoints.event,
      EVENT_ACTION,
      awarenessEnvelope(
        { environment: dfeEnvironment(), cnpj: target.cnpj, accessKey: target.access_key },
        pemFromPfx(certificate.pfx, certificate.passphrase),
      ),
      certificate,
      endpoints.ca,
    );
    const result = parseEventResponse(response);
    if (!result.registered) {
      throw new AppError('FA945', { cause: new Error(`cStat ${result.status}: ${result.message}`) });
    }
    await this.database.withContext((client) => client.query('SELECT app.record_awareness($1, $2)', [summaryId, result.protocol]));
    return { protocol: result.protocol };
  }

  /**
   * Confirmação da Operação pedida na tela. O pedido fica na fila antes de falar com a Sefaz: se
   * ela não responder, a rotina reenvia; se recusar, o motivo fica na nota.
   */
  async confirmOperation(invoiceId: string): Promise<{ protocol: string | null }> {
    const target = await this.database.withContext(async (client) => {
      const { rows } = await client.query<SealedCertificate & { access_key: string; cnpj: string }>(
        'SELECT * FROM app.operation_confirmation_target($1, $2::smallint)',
        [invoiceId, dfeEnvironment()],
      );
      return rows[0];
    });
    const certificate = certificateOf(target);
    const endpoints = dfeEndpoints();
    const response = await postSoap(
      endpoints.event,
      EVENT_ACTION,
      confirmationEnvelope(
        { environment: dfeEnvironment(), cnpj: target.cnpj, accessKey: target.access_key },
        pemFromPfx(certificate.pfx, certificate.passphrase),
      ),
      certificate,
      endpoints.ca,
    );
    const result = parseEventResponse(response);
    await this.database.withContext((client) =>
      client.query('SELECT app.record_operation_confirmation($1, $2, $3, $4)', [
        invoiceId, result.registered, result.protocol, result.registered ? null : result.message || `cStat ${result.status}`,
      ]),
    );
    if (!result.registered) {
      throw new AppError('FA319', { cause: new Error(`cStat ${result.status}: ${result.message}`) });
    }
    return { protocol: result.protocol };
  }
}
