import { createVerify, generateKeyPairSync } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import { FcmClient, fcmMessage, outcomeOf, PushAccessError, serviceAccountFrom, signedAssertion, type Fetch } from './fcm.js';

const { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
const pem = privateKey.export({ type: 'pkcs8', format: 'pem' }).toString();
const file = JSON.stringify({
  type: 'service_account', project_id: 'suri-teste', client_email: 'envio@suri-teste.iam.gserviceaccount.com',
  private_key: pem, token_uri: 'https://oauth2.googleapis.com/token',
}, null, 2);
const account = serviceAccountFrom(file)!;

describe('chave da conta de serviço', () => {
  it('aceita o arquivo direto ou em base64', () => {
    expect(account).toMatchObject({ projectId: 'suri-teste', clientEmail: 'envio@suri-teste.iam.gserviceaccount.com' });
    expect(serviceAccountFrom(Buffer.from(file).toString('base64'))).toEqual(account);
  });

  it('sem valor, ou com valor que não é a chave, não há envio', () => {
    expect(serviceAccountFrom(undefined)).toBeNull();
    expect(serviceAccountFrom('  ')).toBeNull();
    expect(serviceAccountFrom('não é json')).toBeNull();
    expect(serviceAccountFrom('{"project_id":"x"}')).toBeNull();
    expect(serviceAccountFrom(JSON.stringify({ project_id: 'a/b', client_email: 'e', private_key: pem }))).toBeNull();
    expect(serviceAccountFrom(JSON.stringify({ project_id: 'ok', client_email: 'e', private_key: pem, token_uri: 'http://inseguro' }))).toBeNull();
  });
});

describe('pedido de acesso', () => {
  it('é assinado com a chave e vale 1 hora, só para envio de avisos', () => {
    const [header, claims, signature] = signedAssertion(account, 1_800_000_000).split('.');
    expect(JSON.parse(Buffer.from(header, 'base64url').toString())).toEqual({ alg: 'RS256', typ: 'JWT' });
    expect(JSON.parse(Buffer.from(claims, 'base64url').toString())).toEqual({
      iss: account.clientEmail, scope: 'https://www.googleapis.com/auth/firebase.messaging',
      aud: 'https://oauth2.googleapis.com/token', iat: 1_800_000_000, exp: 1_800_003_600,
    });
    expect(createVerify('RSA-SHA256').update(`${header}.${claims}`).verify(publicKey, Buffer.from(signature, 'base64url'))).toBe(true);
  });
});

const alert = { channel_id: 'suri_alert_v1', sound: 'suri_alert', vibrate_timings: ['0s', '1s', '0.3s', '1s'] };

describe('aviso enviado', () => {
  it('leva só o texto fixo do tipo, nunca o conteúdo', () => {
    expect(fcmMessage('endereco', 'support_message')).toEqual({
      message: {
        token: 'endereco', notification: { title: 'Suporte', body: 'Nova mensagem do suporte.' },
        data: { kind: 'support_message' }, android: { priority: 'HIGH', notification: { tag: 'support_message', ...alert } },
      },
    });
    expect(fcmMessage('endereco', 'release_request')).toMatchObject({
      message: { notification: { title: 'Liberações', body: 'Novo pedido de liberação aguardando a sua resposta.' }, data: { kind: 'release_request' } },
    });
  });

  it('a chamada avisa com prazo: depois de 45 segundos não é mais entregue', () => {
    expect(fcmMessage('endereco', 'task')).toEqual({
      message: {
        token: 'endereco', notification: { title: 'Tarefas', body: 'Nova tarefa para você.' },
        data: { kind: 'task' }, android: { priority: 'HIGH', notification: { tag: 'task', ...alert } },
      },
    });
    expect(fcmMessage('endereco', 'schedule').message).toMatchObject({
      notification: { title: 'Escala', body: 'Sua escala foi publicada. Toque para ver.' }, data: { kind: 'schedule' },
    });
    // O alerta de vendas não leva valor nem nome de filial.
    expect(fcmMessage('endereco', 'sales_alert').message).toMatchObject({
      notification: { title: 'Vendas', body: 'Vendas abaixo do normal para o horário. Toque para ver.' }, data: { kind: 'sales_alert' },
    });
    expect(fcmMessage('endereco', 'support_call')).toEqual({
      message: {
        token: 'endereco', notification: { title: 'Suporte', body: 'Chamada do suporte. Toque para atender.' },
        data: { kind: 'support_call' }, android: { priority: 'HIGH', notification: { tag: 'support_call', ...alert }, ttl: '45s' },
      },
    });
  });

  it('traduz a resposta do serviço de mensagens', () => {
    const detail = (errorCode: string) => ({ error: { details: [{ '@type': 'type.googleapis.com/google.firebase.fcm.v1.FcmError', errorCode }] } });
    expect(outcomeOf(200, { name: 'projects/x/messages/1' })).toBe('sent');
    expect(outcomeOf(404, detail('UNREGISTERED'))).toBe('invalid');
    expect(outcomeOf(403, detail('SENDER_ID_MISMATCH'))).toBe('invalid');
    expect(outcomeOf(400, { error: { message: 'The registration token is not a valid FCM registration token' } })).toBe('invalid');
    // Pedido malformado não é culpa do aparelho: o endereço continua valendo.
    expect(outcomeOf(400, { error: { message: 'Invalid JSON payload received.' } })).toBe('rejected');
    for (const status of [401, 403, 429, 500, 503]) expect(outcomeOf(status, null)).toBe('retry');
  });
});

describe('cliente do serviço de mensagens', () => {
  function client(answers: { status: number; body: unknown }[], clock = { now: 1_800_000_000_000 }) {
    const calls: { url: string; headers: Record<string, string>; body: string }[] = [];
    const fetcher: Fetch = (url, init) => {
      calls.push({ url, headers: init.headers, body: init.body });
      const answer = answers.shift() ?? { status: 500, body: null };
      return Promise.resolve({ status: answer.status, json: () => Promise.resolve(answer.body) });
    };
    return { calls, clock, fcm: new FcmClient(account, fetcher, () => clock.now) };
  }

  it('pede o acesso uma vez e reaproveita até perto de vencer', async () => {
    const { calls, clock, fcm } = client([
      { status: 200, body: { access_token: 'acesso-1', expires_in: 3600 } },
      { status: 200, body: {} },
      { status: 200, body: {} },
      { status: 200, body: { access_token: 'acesso-2', expires_in: 3600 } },
      { status: 404, body: { error: { details: [{ errorCode: 'UNREGISTERED' }] } } },
    ]);
    expect(await fcm.send('endereco-a', 'support_message')).toEqual({ outcome: 'sent', status: 200 });
    expect(await fcm.send('endereco-b', 'release_request')).toEqual({ outcome: 'sent', status: 200 });
    expect(calls.map((call) => call.url)).toEqual([
      'https://oauth2.googleapis.com/token',
      'https://fcm.googleapis.com/v1/projects/suri-teste/messages:send',
      'https://fcm.googleapis.com/v1/projects/suri-teste/messages:send',
    ]);
    expect(calls[0].body).toContain('grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer');
    expect(calls[1].headers.Authorization).toBe('Bearer acesso-1');
    expect(JSON.parse(calls[1].body)).toEqual(fcmMessage('endereco-a', 'support_message'));

    clock.now += 3_590_000;
    expect(await fcm.send('endereco-a', 'support_message')).toEqual({ outcome: 'invalid', status: 404 });
    expect(calls[4].headers.Authorization).toBe('Bearer acesso-2');
  });

  it('credencial recusada vira nova tentativa, sem enviar nada', async () => {
    const { calls, fcm } = client([{ status: 400, body: { error: 'invalid_grant' } }]);
    await expect(fcm.send('endereco', 'support_message')).rejects.toBeInstanceOf(PushAccessError);
    expect(calls).toHaveLength(1);
  });
});
