// Publica a homologação depois do CI: aciona o EasyPanel, insiste quando o servidor não atende e só
// termina quando a versão nova responde. Variáveis (segredos do GitHub, nunca aparecem no log):
//   DEPLOY_API, DEPLOY_WEB  endereços que acionam a publicação
//   API_URL, WEB_URL        endereços públicos da homologação
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { notSent, reasonOf, until } from './retry.mjs';
import { apiSourceId } from './source-id.mjs';

const MINUTE = 60_000;

/** Aciona a publicação. Só repete quando o pedido não chegou: assim não se monta a mesma versão duas vezes. */
export async function trigger(name, url, { request = fetch, log = console.log, timing = {} } = {}) {
  let tries = 0;
  const done = await until(async () => {
    tries += 1;
    try {
      const response = await request(url, { method: 'POST', signal: AbortSignal.timeout(30_000) });
      if (response.ok) return 'sent';
      log(`${name}: o EasyPanel respondeu ${response.status} (tentativa ${tries}).`);
      // 5xx: o painel está fora (proxy sem resposta). 4xx não muda repetindo.
      return response.status >= 500 ? undefined : 'refused';
    } catch (error) {
      log(`${name}: sem resposta do servidor, ${reasonOf(error)} (tentativa ${tries}).`);
      // O pedido pode ter chegado: quem diz é a conferência da versão.
      return notSent(error) ? undefined : 'unknown';
    }
  }, { timeoutMs: 5 * MINUTE, everyMs: 20_000, ...timing });
  return done ?? 'unreachable';
}

/** Versão que está no ar (undefined: sem resposta agora). */
async function liveVersion(url, request) {
  try {
    const response = await request(`${url}/health`, { signal: AbortSignal.timeout(10_000) });
    return response.ok ? ((await response.json()).version ?? null) : undefined;
  } catch {
    return undefined;
  }
}

export async function deployApi({ url, deployUrl, expected, request = fetch, log = console.log, timing = {}, checkTiming = {} }) {
  if ((await liveVersion(url, request)) === expected) {
    log('API: nada mudou nela, a versão no ar já é esta.');
    return true;
  }
  const sent = await trigger('API', deployUrl, { request, log, timing });
  if (sent === 'refused' || sent === 'unreachable') return false;
  const ok = await until(async () => ((await liveVersion(url, request)) === expected ? true : undefined), {
    timeoutMs: 8 * MINUTE, everyMs: 10_000, ...checkTiming,
  });
  log(ok ? 'API: versão nova no ar.' : 'API: a versão nova não subiu no prazo. Veja o Deployment History no EasyPanel.');
  return ok === true;
}

async function main() {
  const { DEPLOY_API, DEPLOY_WEB, API_URL } = process.env;
  if (!DEPLOY_API) {
    console.log('::notice::Homologação ainda não configurada: publicação ignorada.');
    return;
  }
  const expected = apiSourceId(resolve(fileURLToPath(import.meta.url), '../../..'));
  if (!(await deployApi({ url: API_URL, deployUrl: DEPLOY_API, expected }))) {
    process.exitCode = 1;
    return;
  }
  if (!DEPLOY_WEB) {
    console.log('::notice::Retaguarda sem publicação automática: publique à mão no EasyPanel.');
    return;
  }
  const sent = await trigger('Retaguarda', DEPLOY_WEB);
  if (sent !== 'sent') process.exitCode = 1;
  else console.log('::notice::Retaguarda da homologação acionada no EasyPanel.');
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) await main();
