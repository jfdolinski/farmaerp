// Serviço falso do WhatsApp para os testes de integração: nenhum teste fala com o WhatsApp de verdade.
export const CONFIG = { url: 'http://evolution.test:8080', apiKey: 'chave-de-teste-0123456789', webhookUrl: 'http://api.test:3000' };

export type Json = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

/** Serviço falso: guarda as conexões em memória e responde como a Evolution API. */
export class FakeEvolution {
  readonly instances = new Map<string, { state: 'open' | 'connecting' | 'close'; webhook: Json | null }>();
  readonly sent: { instance: string; number: string; text: string; file?: { name: string; mimetype: string; pdf: Buffer } }[] = [];
  down = false;
  /** Resposta do próximo envio: 'ok', 'no_whatsapp', 'closed' ou 'error'. */
  nextSend: 'ok' | 'no_whatsapp' | 'closed' | 'error' = 'ok';
  private counter = 0;

  readonly fetcher = async (url: string, init: RequestInit): Promise<Response> => {
    if (this.down) throw new TypeError('fetch failed');
    const reply = (status: number, body: unknown) => new Response(JSON.stringify(body), { status });
    if ((init.headers as Record<string, string>).apikey !== CONFIG.apiKey) return reply(401, {});
    const { pathname, searchParams } = new URL(url);
    const body = init.body ? (JSON.parse(init.body as string) as Json) : {};
    const [, area, action, name] = pathname.split('/');
    const instance = this.instances.get(name ?? searchParams.get('instanceName') ?? '');
    if (area === 'instance' && action === 'create') {
      if (this.instances.has(body.instanceName)) return reply(403, { status: 403 });
      this.instances.set(body.instanceName, { state: 'connecting', webhook: body.webhook });
      return reply(201, { instance: { instanceName: body.instanceName }, qrcode: { pairingCode: null, code: '2@a', base64: 'data:image/png;base64,QUJD', count: 1 } });
    }
    if (!instance) return reply(404, { status: 404, response: { message: ['The instance does not exist'] } });
    if (area === 'instance' && action === 'connectionState') return reply(200, { instance: { instanceName: name, state: instance.state } });
    if (area === 'instance' && action === 'connect') {
      if (instance.state === 'open') return reply(200, { instance: { instanceName: name, state: 'open' } });
      instance.state = 'connecting';
      return reply(200, { pairingCode: null, code: '2@b', base64: 'data:image/png;base64,REVG', count: 2 });
    }
    if (area === 'instance' && action === 'fetchInstances') return reply(200, [{ name, ownerJid: instance.state === 'open' ? '554130001000@s.whatsapp.net' : null }]);
    if (area === 'instance' && action === 'logout') {
      instance.state = 'close';
      return reply(200, { status: 'SUCCESS' });
    }
    if (area === 'webhook' && action === 'set') {
      instance.webhook = body.webhook;
      return reply(201, {});
    }
    if (area === 'message' && (action === 'sendText' || action === 'sendMedia')) {
      const outcome = this.nextSend;
      this.nextSend = 'ok';
      if (outcome === 'no_whatsapp') return reply(400, { status: 400, response: { message: [{ exists: false, jid: `${body.number}@s.whatsapp.net`, number: body.number }] } });
      if (outcome === 'closed') return reply(500, { status: 500, response: { message: 'Error: Connection Closed' } });
      if (outcome === 'error') return reply(500, { status: 500 });
      if (action === 'sendMedia') {
        if (body.mediatype !== 'document' || typeof body.media !== 'string') return reply(400, { status: 400, response: { message: ['mídia inválida'] } });
        this.sent.push({ instance: name, number: body.number, text: body.caption, file: { name: body.fileName, mimetype: body.mimetype, pdf: Buffer.from(body.media, 'base64') } });
      } else this.sent.push({ instance: name, number: body.number, text: body.text });
      return reply(201, { key: { remoteJid: `${body.number}@s.whatsapp.net`, fromMe: true, id: `MSG${++this.counter}` }, status: 'PENDING' });
    }
    return reply(404, {});
  };
}
