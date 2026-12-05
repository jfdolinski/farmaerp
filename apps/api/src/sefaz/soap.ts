import { request } from 'node:https';
import { rootCertificates } from 'node:tls';
import { ICP_BRASIL_ROOTS } from './icp-brasil-roots.js';
import { LETS_ENCRYPT_ROOTS } from './lets-encrypt-roots.js';
import { AppError } from '../observability/app-error.js';

const MAX_RESPONSE_BYTES = 20 * 1024 * 1024;
const TIMEOUT_MS = 30_000;
/**
 * Raízes do Node, as da ICP-Brasil (a Sefaz-PR, por exemplo, usa certificado da ICP-Brasil) e as
 * novas da Let's Encrypt (o serviço de eventos do Ambiente Nacional).
 */
const SEFAZ_CA = [...rootCertificates, ...ICP_BRASIL_ROOTS, ...LETS_ENCRYPT_ROOTS];

export interface ClientCertificate {
  pfx: Buffer;
  passphrase: string;
}

export interface HttpsResult {
  status: number;
  body: string;
}

/** Detalhe do FA944 quando a chamada nem chegou ao servidor (sem conexão, TLS ou tempo ao conectar). */
export const NOT_REACHED = 'not_reached';

/** A falha aconteceu antes de o pedido chegar ao servidor: a Sefaz não recebeu nada. */
export const notReached = (error: unknown): boolean => error instanceof AppError && error.code === 'FA944' && error.detail === NOT_REACHED;

/**
 * Chamada HTTPS com o certificado A1 da filial no TLS. Falha de rede, tempo esgotado ou resposta
 * grande demais vira FA944; a causa técnica vai só para o log, sem o certificado. Falha antes de a
 * conexão TLS ficar pronta leva o detalhe NOT_REACHED (o pedido não saiu).
 */
export function httpsCall(
  url: string,
  options: { method: 'GET' | 'POST'; headers?: Record<string, string | number>; body?: string },
  certificate: ClientCertificate,
  ca?: string,
): Promise<HttpsResult> {
  return new Promise((resolve, reject) => {
    let settled = false;
    let connected = false;
    const fail = (reason: string) => {
      if (settled) return;
      settled = true;
      reject(new AppError('FA944', { cause: new Error(reason), ...(connected ? {} : { detail: NOT_REACHED }) }));
    };
    const body = options.body === undefined ? undefined : Buffer.from(options.body, 'utf8');
    const req = request(
      url,
      {
        method: options.method,
        pfx: certificate.pfx,
        passphrase: certificate.passphrase,
        ca: ca ?? SEFAZ_CA,
        minVersion: 'TLSv1.2',
        timeout: TIMEOUT_MS,
        headers: { ...options.headers, ...(body ? { 'Content-Length': body.length } : {}) },
      },
      (res) => {
        const chunks: Buffer[] = [];
        let size = 0;
        res.on('data', (chunk: Buffer) => {
          size += chunk.length;
          if (size > MAX_RESPONSE_BYTES) {
            req.destroy();
            fail('resposta grande demais');
            return;
          }
          chunks.push(chunk);
        });
        res.on('end', () => {
          if (settled) return;
          settled = true;
          resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString('utf8') });
        });
        res.on('error', (error) => fail(`resposta: ${error.message}`));
      },
    );
    req.on('socket', (socket) => {
      socket.once('secureConnect', () => {
        connected = true;
      });
    });
    req.on('timeout', () => {
      req.destroy();
      fail('tempo esgotado');
    });
    req.on('error', (error) => fail(`conexão: ${(error as NodeJS.ErrnoException).code ?? error.message}`));
    req.end(body);
  });
}

/** Chamada SOAP 1.2 da Sefaz. Resposta que não seja 200 também vira FA944. */
export async function postSoap(
  url: string,
  action: string,
  envelope: string,
  certificate: ClientCertificate,
  ca?: string,
): Promise<string> {
  const result = await httpsCall(
    url,
    { method: 'POST', headers: { 'Content-Type': `application/soap+xml; charset=utf-8; action="${action}"` }, body: envelope },
    certificate,
    ca,
  );
  if (result.status !== 200) {
    throw new AppError('FA944', { cause: new Error(`HTTP ${result.status}`) });
  }
  return result.body;
}
