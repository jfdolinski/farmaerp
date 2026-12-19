import { EvolutionClient, evolutionConfig, EvolutionUnavailable, validWebhookToken, WEBHOOK_HEADER, webhookToken } from './evolution-client.js';

const CONFIG = { url: 'http://evolution:8080', apiKey: 'chave-de-teste-0123456789', webhookUrl: 'http://api:3000' };
const INSTANCE = 'suri-019a0000000070008000000000000004';
const reply = (status: number, body: unknown) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

function clientWith(answer: (url: string, init: RequestInit) => Response | Promise<Response>) {
  const calls: { url: string; init: RequestInit }[] = [];
  const client = new EvolutionClient(CONFIG, async (url, init) => {
    calls.push({ url, init });
    return answer(url, init);
  });
  return { client, calls };
}

describe('configuração do serviço do WhatsApp', () => {
  it('só liga com endereço, chave e endereço de retorno válidos', () => {
    expect(evolutionConfig({ EVOLUTION_URL: 'http://evolution:8080/', EVOLUTION_API_KEY: ' chave-de-teste-0123456789 ', EVOLUTION_WEBHOOK_URL: 'http://api:3000/' })).toEqual(CONFIG);
    expect(evolutionConfig({})).toBeNull();
    expect(evolutionConfig({ EVOLUTION_URL: 'http://evolution:8080', EVOLUTION_API_KEY: 'chave-de-teste-0123456789' })).toBeNull();
    expect(evolutionConfig({ EVOLUTION_URL: 'evolution:8080', EVOLUTION_API_KEY: 'chave-de-teste-0123456789', EVOLUTION_WEBHOOK_URL: 'http://api:3000' })).toBeNull();
    expect(evolutionConfig({ EVOLUTION_URL: 'http://evolution:8080', EVOLUTION_API_KEY: 'curta', EVOLUTION_WEBHOOK_URL: 'http://api:3000' })).toBeNull();
  });

  it('o aviso do serviço só vale com o valor da própria conexão', () => {
    const token = webhookToken(CONFIG.apiKey, INSTANCE);
    expect(validWebhookToken(CONFIG.apiKey, INSTANCE, token)).toBe(true);
    expect(validWebhookToken(CONFIG.apiKey, 'suri-019a0000000070008000000000000005', token)).toBe(false);
    expect(validWebhookToken('outra-chave-0123456789abc', INSTANCE, token)).toBe(false);
    for (const bad of [undefined, '', 'abc', token.toUpperCase(), [token]]) expect(validWebhookToken(CONFIG.apiKey, INSTANCE, bad)).toBe(false);
  });
});

describe('cliente do serviço do WhatsApp', () => {
  it('cria a conexão com os avisos apontados para esta API e devolve o QR Code', async () => {
    const { client, calls } = clientWith(() => reply(201, { instance: { instanceName: INSTANCE }, qrcode: { pairingCode: null, code: '2@x', base64: 'data:image/png;base64,AAAA', count: 1 } }));
    expect(await client.create(INSTANCE)).toEqual({ image: 'data:image/png;base64,AAAA', pairingCode: null });
    expect(calls[0].url).toBe('http://evolution:8080/instance/create');
    expect((calls[0].init.headers as Record<string, string>).apikey).toBe(CONFIG.apiKey);
    const body = JSON.parse(calls[0].init.body as string);
    expect(body).toMatchObject({ instanceName: INSTANCE, integration: 'WHATSAPP-BAILEYS', qrcode: true, groupsIgnore: true });
    expect(body.webhook).toEqual({
      enabled: true, url: 'http://api:3000/integrations/whatsapp/webhook', byEvents: false, base64: false,
      headers: { [WEBHOOK_HEADER]: webhookToken(CONFIG.apiKey, INSTANCE) }, events: ['CONNECTION_UPDATE', 'MESSAGES_UPDATE'],
    });
  });

  it('situação: aberta, lendo, fechada, não criada; resposta estranha ou serviço fora é falha', async () => {
    for (const state of ['open', 'connecting', 'close'] as const) {
      expect(await clientWith(() => reply(200, { instance: { instanceName: INSTANCE, state } })).client.state(INSTANCE)).toBe(state);
    }
    expect(await clientWith(() => reply(404, { status: 404, error: 'Not Found' })).client.state(INSTANCE)).toBe('missing');
    await expect(clientWith(() => reply(200, { instance: { state: 'outra' } })).client.state(INSTANCE)).rejects.toMatchObject({ reason: 'invalid_response' });
    await expect(clientWith(() => reply(500, {})).client.state(INSTANCE)).rejects.toMatchObject({ reason: 'HTTP 500' });
    await expect(clientWith(() => { throw new TypeError('fetch failed'); }).client.state(INSTANCE)).rejects.toBeInstanceOf(EvolutionUnavailable);
    await expect(clientWith(() => { throw new DOMException('demorou', 'TimeoutError'); }).client.state(INSTANCE)).rejects.toMatchObject({ reason: 'timeout' });
  });

  it('pede o QR Code da vez; imagem que não é imagem é descartada; conectada não traz QR Code', async () => {
    expect(await clientWith(() => reply(200, { pairingCode: 'ABCD1234', code: '2@y', base64: 'data:image/png;base64,BBBB', count: 2 })).client.connect(INSTANCE))
      .toEqual({ image: 'data:image/png;base64,BBBB', pairingCode: 'ABCD1234' });
    expect(await clientWith(() => reply(200, { base64: 'javascript:alert(1)' })).client.connect(INSTANCE)).toEqual({ image: null, pairingCode: null });
    expect(await clientWith(() => reply(200, { instance: { instanceName: INSTANCE, state: 'open' } })).client.connect(INSTANCE)).toEqual({ image: null, pairingCode: null });
  });

  it('o número conectado vem só com dígitos', async () => {
    expect(await clientWith(() => reply(200, [{ name: INSTANCE, ownerJid: '554130001000:12@s.whatsapp.net' }])).client.owner(INSTANCE)).toBe('554130001000');
    expect(await clientWith(() => reply(200, [{ name: INSTANCE, ownerJid: null }])).client.owner(INSTANCE)).toBeNull();
    expect(await clientWith(() => reply(404, {})).client.owner(INSTANCE)).toBeNull();
  });

  it('sair do número aceita "já estava desconectada"', async () => {
    await clientWith(() => reply(200, { status: 'SUCCESS' })).client.logout(INSTANCE);
    await clientWith(() => reply(400, { status: 400 })).client.logout(INSTANCE);
    await expect(clientWith(() => reply(500, {})).client.logout(INSTANCE)).rejects.toBeInstanceOf(EvolutionUnavailable);
  });

  it('envio: saiu, número sem WhatsApp, conexão caída e falha passageira', async () => {
    const sent = clientWith(() => reply(201, { key: { remoteJid: '5541999990000@s.whatsapp.net', fromMe: true, id: '3EB0ABC' }, status: 'PENDING' }));
    expect(await sent.client.sendText(INSTANCE, '5541999990000', 'Olá', 1500)).toEqual({ outcome: 'sent', externalId: '3EB0ABC' });
    expect(sent.calls[0].url).toBe(`http://evolution:8080/message/sendText/${INSTANCE}`);
    expect(JSON.parse(sent.calls[0].init.body as string)).toEqual({ number: '5541999990000', text: 'Olá', delay: 1500, linkPreview: false });

    const send = (answer: () => Response) => clientWith(answer).client.sendText(INSTANCE, '5541999990000', 'Olá', 0);
    expect(await send(() => reply(400, { status: 400, error: 'Bad Request', response: { message: [{ exists: false, jid: '5541999990000@s.whatsapp.net', number: '5541999990000' }] } })))
      .toEqual({ outcome: 'invalid', error: 'HTTP 400' });
    expect(await send(() => reply(400, { status: 400, response: { message: ['texto obrigatório'] } }))).toEqual({ outcome: 'retry', error: 'HTTP 400' });
    expect(await send(() => reply(404, { status: 404, response: { message: ['The instance does not exist'] } }))).toEqual({ outcome: 'disconnected', error: 'HTTP 404' });
    expect(await send(() => reply(500, { status: 500, response: { message: 'Error: Connection Closed' } }))).toEqual({ outcome: 'disconnected', error: 'HTTP 500' });
    expect(await send(() => reply(500, { status: 500 }))).toEqual({ outcome: 'retry', error: 'HTTP 500' });
    expect(await send(() => reply(201, { status: 'PENDING' }))).toEqual({ outcome: 'retry', error: 'invalid_response' });
    expect(await send(() => { throw new TypeError('fetch failed'); })).toEqual({ outcome: 'retry', error: 'network' });
    expect(await send(() => { throw new DOMException('demorou', 'TimeoutError'); })).toEqual({ outcome: 'retry', error: 'timeout' });
  });

  it('envio com PDF: vai como documento, com o texto na legenda', async () => {
    const sent = clientWith(() => reply(201, { key: { id: '3EB0PDF' }, status: 'PENDING' }));
    const pdf = Buffer.from('%PDF-1.4 teste');
    expect(await sent.client.sendDocument(INSTANCE, '554133334444', 'Segue o pedido.', { name: 'Pedido-de-compra-7.pdf', pdf }, 1200))
      .toEqual({ outcome: 'sent', externalId: '3EB0PDF' });
    expect(sent.calls[0].url).toBe(`http://evolution:8080/message/sendMedia/${INSTANCE}`);
    expect(JSON.parse(sent.calls[0].init.body as string)).toEqual({
      number: '554133334444', mediatype: 'document', mimetype: 'application/pdf', media: pdf.toString('base64'),
      fileName: 'Pedido-de-compra-7.pdf', caption: 'Segue o pedido.', delay: 1200,
    });
    const failed = clientWith(() => reply(500, { status: 500, response: { message: 'Error: Connection Closed' } }));
    expect(await failed.client.sendDocument(INSTANCE, '554133334444', 'Oi', { name: 'a.pdf', pdf }, 0)).toEqual({ outcome: 'disconnected', error: 'HTTP 500' });
  });
});
