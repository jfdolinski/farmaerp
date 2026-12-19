import { createHmac, timingSafeEqual } from 'node:crypto';

/**
 * Ligação com o serviço do WhatsApp (Evolution API 2.x), que roda ao lado da API. O endereço e a
 * chave vêm do ambiente (EVOLUTION_URL e EVOLUTION_API_KEY); EVOLUTION_WEBHOOK_URL é o endereço
 * desta API como o serviço a enxerga, para ele avisar a conexão e a entrega das mensagens. Sem os
 * três, o WhatsApp fica desligado. A chave nunca vai para o log nem para a URL; o telefone e o texto
 * das mensagens nunca são guardados fora da fila: das respostas ficam só o status HTTP e um código.
 */
export type Fetcher = (url: string, init: RequestInit) => Promise<Response>;

export interface EvolutionConfig {
  url: string;
  apiKey: string;
  webhookUrl: string;
}

const HTTP_URL = /^https?:\/\/[^\s/?#]+(\/[^\s?#]*)?$/;

export function evolutionConfig(env: NodeJS.ProcessEnv = process.env): EvolutionConfig | null {
  const url = env.EVOLUTION_URL?.trim().replace(/\/+$/, '');
  const webhookUrl = env.EVOLUTION_WEBHOOK_URL?.trim().replace(/\/+$/, '');
  const apiKey = env.EVOLUTION_API_KEY?.trim();
  if (!url || !webhookUrl || !apiKey || !HTTP_URL.test(url) || !HTTP_URL.test(webhookUrl) || apiKey.length < 16) return null;
  return { url, apiKey, webhookUrl };
}

/** Nome da conexão de uma filial no serviço. */
export const INSTANCE = /^suri-[0-9a-f]{32}$/;

/** Cabeçalho com que o serviço prova que o aviso é dele: um valor por conexão, derivado da chave. */
export const WEBHOOK_HEADER = 'x-suri-token';
export const webhookToken = (apiKey: string, instance: string): string =>
  createHmac('sha256', apiKey).update(`whatsapp-webhook:${instance}`).digest('hex');

export function validWebhookToken(apiKey: string, instance: string, received: unknown): boolean {
  if (typeof received !== 'string' || !/^[0-9a-f]{64}$/.test(received)) return false;
  return timingSafeEqual(Buffer.from(webhookToken(apiKey, instance), 'hex'), Buffer.from(received, 'hex'));
}

/** Situação da conexão: aberta, lendo o QR Code, fechada ou ainda não criada no serviço. */
export type ConnectionState = 'open' | 'connecting' | 'close' | 'missing';

export interface QrCode {
  /** Imagem do QR Code (data:image/png;base64,...). */
  image: string | null;
  /** Código para digitar no celular, quando o serviço oferece. */
  pairingCode: string | null;
}

/**
 * Como o envio terminou, no vocabulário da fila (app.whatsapp_result):
 *   sent: saiu; invalid: o número não tem WhatsApp; disconnected: o número da filial caiu;
 *   retry: falha passageira.
 */
export interface SendOutcome {
  outcome: 'sent' | 'invalid' | 'disconnected' | 'retry';
  externalId?: string;
  /** "HTTP 500", "timeout", "network" ou "invalid_response". */
  error?: string;
}

/** Falha ao falar com o serviço fora do envio (ligar, consultar, desligar). */
export class EvolutionUnavailable extends Error {
  constructor(readonly reason: string) {
    super(`Serviço do WhatsApp: ${reason}`);
    this.name = 'EvolutionUnavailable';
  }
}

const TIMEOUT_MS = 20_000;
/** O envio espera o "digitando" antes de sair. */
const SEND_TIMEOUT_MS = 45_000;
const EVENTS = ['CONNECTION_UPDATE', 'MESSAGES_UPDATE'];
const record = (value: unknown): Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {};
const text = (value: unknown): string | null => (typeof value === 'string' && value !== '' ? value : null);

function qrOf(body: unknown): QrCode {
  const root = record(body);
  const source = 'qrcode' in root ? record(root.qrcode) : root;
  const image = text(source.base64);
  return { image: image && /^data:image\/[a-z+]+;base64,[A-Za-z0-9+/=]+$/.test(image) ? image : null, pairingCode: text(source.pairingCode) };
}

const stateOf = (value: unknown): ConnectionState | null => (value === 'open' || value === 'connecting' || value === 'close' ? value : null);

export class EvolutionClient {
  constructor(
    private readonly config: EvolutionConfig,
    private readonly fetcher: Fetcher = fetch,
  ) {}

  private async call(method: string, path: string, body?: unknown, timeoutMs = TIMEOUT_MS): Promise<Response | string> {
    try {
      return await this.fetcher(`${this.config.url}${path}`, {
        method,
        redirect: 'manual',
        signal: AbortSignal.timeout(timeoutMs),
        headers: { apikey: this.config.apiKey, Accept: 'application/json', ...(body === undefined ? {} : { 'Content-Type': 'application/json' }) },
        ...(body === undefined ? {} : { body: JSON.stringify(body) }),
      });
    } catch (error) {
      const name = error instanceof Error ? error.name : '';
      return name === 'TimeoutError' || name === 'AbortError' ? 'timeout' : 'network';
    }
  }

  private async json(method: string, path: string, body?: unknown, accept: number[] = []): Promise<{ status: number; body: unknown }> {
    const response = await this.call(method, path, body);
    if (typeof response === 'string') throw new EvolutionUnavailable(response);
    if (!response.ok && !accept.includes(response.status)) throw new EvolutionUnavailable(`HTTP ${response.status}`);
    return { status: response.status, body: await response.json().catch(() => null) };
  }

  private webhook(instance: string) {
    return {
      enabled: true,
      url: `${this.config.webhookUrl}/integrations/whatsapp/webhook`,
      byEvents: false,
      base64: false,
      headers: { [WEBHOOK_HEADER]: webhookToken(this.config.apiKey, instance) },
      events: EVENTS,
    };
  }

  async state(instance: string): Promise<ConnectionState> {
    const { status, body } = await this.json('GET', `/instance/connectionState/${instance}`, undefined, [404]);
    if (status === 404) return 'missing';
    const state = stateOf(record(record(body).instance).state);
    if (!state) throw new EvolutionUnavailable('invalid_response');
    return state;
  }

  /** Cria a conexão da filial (só conversas individuais, sem ler nem guardar o histórico) e devolve o QR Code. */
  async create(instance: string): Promise<QrCode> {
    const { body } = await this.json('POST', '/instance/create', {
      instanceName: instance,
      integration: 'WHATSAPP-BAILEYS',
      qrcode: true,
      groupsIgnore: true,
      syncFullHistory: false,
      readMessages: false,
      webhook: this.webhook(instance),
    });
    return qrOf(body);
  }

  /** Aponta os avisos da conexão para esta API (o endereço ou a chave podem ter mudado). */
  async setWebhook(instance: string): Promise<void> {
    await this.json('POST', `/webhook/set/${instance}`, { webhook: this.webhook(instance) });
  }

  /** Pede a conexão: devolve o QR Code da vez (ou nada, se já está conectada). */
  async connect(instance: string): Promise<QrCode> {
    const { body } = await this.json('GET', `/instance/connect/${instance}`);
    return qrOf(body);
  }

  /** O número conectado (só dígitos), se o serviço informar. */
  async owner(instance: string): Promise<string | null> {
    const { body } = await this.json('GET', `/instance/fetchInstances?instanceName=${instance}`, undefined, [404]);
    const first = record(Array.isArray(body) ? body[0] : body);
    const jid = text(first.ownerJid) ?? text(record(first.instance).owner);
    const digits = jid?.split('@')[0].split(':')[0].replace(/\D/g, '') ?? '';
    return /^\d{8,15}$/.test(digits) ? digits : null;
  }

  /** Sai do WhatsApp neste número (a conexão fica criada, pronta para ler outro QR Code). */
  async logout(instance: string): Promise<void> {
    // 400: já estava desconectada; 404: nunca foi criada.
    await this.json('DELETE', `/instance/logout/${instance}`, undefined, [400, 404]);
  }

  async sendText(instance: string, phone: string, message: string, typingMs: number): Promise<SendOutcome> {
    return this.send(`/message/sendText/${instance}`, { number: phone, text: message, delay: typingMs, linkPreview: false });
  }

  /** Envia um PDF como documento, com o texto da mensagem como legenda. */
  async sendDocument(instance: string, phone: string, message: string, file: { name: string; pdf: Buffer }, typingMs: number): Promise<SendOutcome> {
    return this.send(`/message/sendMedia/${instance}`, {
      number: phone, mediatype: 'document', mimetype: 'application/pdf', media: file.pdf.toString('base64'), fileName: file.name, caption: message, delay: typingMs,
    });
  }

  private async send(path: string, payload: unknown): Promise<SendOutcome> {
    const response = await this.call('POST', path, payload, SEND_TIMEOUT_MS);
    if (typeof response === 'string') return { outcome: 'retry', error: response };
    const body = record(await response.json().catch(() => null));
    if (response.ok) {
      const id = text(record(body.key).id);
      return id ? { outcome: 'sent', externalId: id.slice(0, 100) } : { outcome: 'retry', error: 'invalid_response' };
    }
    const error = `HTTP ${response.status}`;
    // 400 com "exists: false": o número não tem WhatsApp.
    const details = record(body.response).message;
    if (response.status === 400 && Array.isArray(details) && details.some((item) => record(item).exists === false)) return { outcome: 'invalid', error };
    if (response.status === 404) return { outcome: 'disconnected', error };
    // Conexão fechada no meio do envio: o serviço responde erro com esse texto.
    if (/connection closed|not connected|is not connected/i.test(JSON.stringify(body).slice(0, 2000))) return { outcome: 'disconnected', error };
    return { outcome: 'retry', error };
  }
}
