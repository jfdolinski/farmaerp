import { createSign } from 'node:crypto';

/** Tipos de aviso que o banco põe na fila: mensagem do suporte, pedido de liberação, chamada do suporte, nova tarefa, escala publicada e vendas abaixo do normal. */
export type PushKind = 'support_message' | 'release_request' | 'support_call' | 'task' | 'schedule' | 'sales_alert';
/**
 * Resultado de um envio: entregue ao serviço de mensagens; endereço que não vale mais (o aparelho
 * sai de uso); tentar depois (serviço fora, limite, credencial); ou recusado sem culpa do aparelho.
 */
export type PushOutcome = 'sent' | 'invalid' | 'retry' | 'rejected';

export interface ServiceAccount {
  projectId: string;
  clientEmail: string;
  privateKey: string;
  tokenUri: string;
}

const SCOPE = 'https://www.googleapis.com/auth/firebase.messaging';
const TIMEOUT_MS = 10_000;

/** O aviso nunca leva o conteúdo: só diz que há algo esperando. */
const TEXTS: Record<PushKind, { title: string; body: string }> = {
  support_message: { title: 'Suporte', body: 'Nova mensagem do suporte.' },
  release_request: { title: 'Liberações', body: 'Novo pedido de liberação aguardando a sua resposta.' },
  support_call: { title: 'Suporte', body: 'Chamada do suporte. Toque para atender.' },
  task: { title: 'Tarefas', body: 'Nova tarefa para você.' },
  schedule: { title: 'Escala', body: 'Sua escala foi publicada. Toque para ver.' },
  sales_alert: { title: 'Vendas', body: 'Vendas abaixo do normal para o horário. Toque para ver.' },
};

/**
 * Lê a chave da conta de serviço do Firebase da variável FCM_SERVICE_ACCOUNT: o conteúdo do arquivo
 * .json, direto ou em base64. Sem a variável (ou com ela inválida) não há envio.
 */
export function serviceAccountFrom(value: string | undefined): ServiceAccount | null {
  const raw = value?.trim();
  if (!raw) return null;
  try {
    const text = raw.startsWith('{') ? raw : Buffer.from(raw, 'base64').toString('utf8');
    const parsed = JSON.parse(text) as Record<string, unknown>;
    const field = (name: string) => (typeof parsed[name] === 'string' ? (parsed[name] as string).trim() : '');
    const account = {
      projectId: field('project_id'),
      clientEmail: field('client_email'),
      privateKey: field('private_key'),
      tokenUri: field('token_uri') || 'https://oauth2.googleapis.com/token',
    };
    if (!account.projectId || !account.clientEmail || !account.privateKey.includes('PRIVATE KEY')) return null;
    if (!/^[a-z0-9-]+$/.test(account.projectId) || !account.tokenUri.startsWith('https://')) return null;
    return account;
  } catch {
    return null;
  }
}

const base64Url = (value: string | Buffer) => Buffer.from(value).toString('base64url');

/** Pedido de acesso assinado com a chave da conta de serviço (vale 1 hora). */
export function signedAssertion(account: ServiceAccount, nowSeconds: number): string {
  const header = base64Url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  const claims = base64Url(JSON.stringify({
    iss: account.clientEmail, scope: SCOPE, aud: account.tokenUri, iat: nowSeconds, exp: nowSeconds + 3600,
  }));
  const signature = createSign('RSA-SHA256').update(`${header}.${claims}`).sign(account.privateKey);
  return `${header}.${claims}.${base64Url(signature)}`;
}

/**
 * Alerta do Suri Equipe: canal do Android com o som próprio e a vibração longa (StaffApplication.kt).
 * App antigo, sem o canal, mostra a notificação com o som padrão. O som e a vibração do próprio aviso
 * só valem no Android 7, que não tem canais.
 */
export const ALERT_CHANNEL = 'suri_alert_v1';
const ALERT = { channel_id: ALERT_CHANNEL, sound: 'suri_alert', vibrate_timings: ['0s', '1s', '0.3s', '1s'] };

/** O que vai para o serviço de mensagens: texto fixo do tipo e o tipo, para o app abrir a tela certa. */
export function fcmMessage(token: string, kind: PushKind): Record<string, unknown> {
  return {
    message: {
      token,
      notification: TEXTS[kind],
      data: { kind },
      // "tag": um aviso novo do mesmo tipo substitui o anterior na barra do celular.
      // A chamada toca por 45 segundos: aviso que não chegou nesse tempo não é entregue depois.
      android: { priority: 'HIGH', notification: { tag: kind, ...ALERT }, ...(kind === 'support_call' ? { ttl: '45s' } : {}) },
    },
  };
}

/** Traduz a resposta do serviço de mensagens. */
export function outcomeOf(status: number, body: unknown): PushOutcome {
  if (status >= 200 && status < 300) return 'sent';
  const error = (body as { error?: { message?: unknown; details?: unknown } } | null)?.error;
  const details = Array.isArray(error?.details) ? (error.details as { errorCode?: unknown }[]) : [];
  const code = details.map((detail) => detail?.errorCode).find((value) => typeof value === 'string');
  if (status === 404 || code === 'UNREGISTERED' || code === 'SENDER_ID_MISMATCH') return 'invalid';
  if (status === 400) {
    return typeof error?.message === 'string' && /registration token/i.test(error.message) ? 'invalid' : 'rejected';
  }
  if (status === 401 || status === 403 || status === 429 || status >= 500) return 'retry';
  return 'rejected';
}

export type Fetch = (url: string, init: { method: string; headers: Record<string, string>; body: string; signal: AbortSignal }) => Promise<{
  status: number;
  json(): Promise<unknown>;
}>;

/** Falha ao obter o acesso (credencial errada, serviço fora): tenta de novo depois. */
export class PushAccessError extends Error {
  constructor(readonly status: number) {
    super(`acesso ao serviço de mensagens recusado (${status})`);
  }
}

/** Fala com o Firebase Cloud Messaging (HTTP v1). */
export class FcmClient {
  private access: { token: string; expiresAt: number } | undefined;

  constructor(
    private readonly account: ServiceAccount,
    private readonly fetcher: Fetch = (url, init) => fetch(url, init),
    private readonly now: () => number = Date.now,
  ) {}

  private async accessToken(): Promise<string> {
    if (this.access && this.access.expiresAt > this.now() + 60_000) return this.access.token;
    const assertion = signedAssertion(this.account, Math.floor(this.now() / 1000));
    const response = await this.fetcher(this.account.tokenUri, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion }).toString(),
      signal: AbortSignal.timeout(TIMEOUT_MS),
    });
    const body = (await response.json().catch(() => null)) as { access_token?: unknown; expires_in?: unknown } | null;
    if (response.status !== 200 || typeof body?.access_token !== 'string') throw new PushAccessError(response.status);
    const seconds = typeof body.expires_in === 'number' ? body.expires_in : 3600;
    this.access = { token: body.access_token, expiresAt: this.now() + seconds * 1000 };
    return this.access.token;
  }

  async send(token: string, kind: PushKind): Promise<{ outcome: PushOutcome; status: number }> {
    const access = await this.accessToken();
    const response = await this.fetcher(`https://fcm.googleapis.com/v1/projects/${this.account.projectId}/messages:send`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${access}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(fcmMessage(token, kind)),
      signal: AbortSignal.timeout(TIMEOUT_MS),
    });
    const body = await response.json().catch(() => null);
    // Acesso recusado: o próximo envio pede outro.
    if (response.status === 401) this.access = undefined;
    return { outcome: outcomeOf(response.status, body), status: response.status };
  }
}
