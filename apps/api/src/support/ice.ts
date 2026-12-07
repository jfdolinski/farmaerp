import { createHmac } from 'node:crypto';

export interface IceServer {
  urls: string[];
  username?: string;
  credential?: string;
}

/** Quanto vale a senha temporária do servidor de apoio: cobre a chamada mais longa razoável. */
const TURN_TTL_SECONDS = 6 * 60 * 60;

const list = (value: string | undefined) =>
  (value ?? '').split(',').map((item) => item.trim()).filter((item) => /^(stun|turn|turns):[A-Za-z0-9.\-:[\]?=]+$/.test(item));

/**
 * Servidores que ajudam os dois aparelhos da chamada a se encontrarem.
 * - STUN_URLS: descobre o endereço de cada lado (padrão: o público do Google; "off" desliga).
 * - TURN_URLS + TURN_SECRET: o servidor de apoio da VPS (coturn com "use-auth-secret"), por onde a
 *   chamada passa quando as redes não deixam a conexão direta. A senha entregue a cada chamada é
 *   temporária, derivada do segredo; o segredo nunca sai da API.
 */
export function iceServers(env: NodeJS.ProcessEnv = process.env, nowSeconds = Math.floor(Date.now() / 1000)): IceServer[] {
  const servers: IceServer[] = [];
  const stun = env.STUN_URLS?.trim() === 'off' ? [] : list(env.STUN_URLS ?? 'stun:stun.l.google.com:19302').filter((url) => url.startsWith('stun:'));
  if (stun.length > 0) servers.push({ urls: stun });
  const turn = list(env.TURN_URLS).filter((url) => !url.startsWith('stun:'));
  const secret = env.TURN_SECRET?.trim();
  if (turn.length > 0 && secret) {
    const username = `${nowSeconds + TURN_TTL_SECONDS}:suri`;
    servers.push({ urls: turn, username, credential: createHmac('sha1', secret).update(username).digest('base64') });
  }
  return servers;
}
