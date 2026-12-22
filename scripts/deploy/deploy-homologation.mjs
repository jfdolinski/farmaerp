// Publica a homologação depois do CI: aciona o EasyPanel, insiste quando o servidor não atende e só
// termina quando a versão nova responde. Variáveis (segredos do GitHub, nunca aparecem no log):
//   DEPLOY_API, DEPLOY_WEB  endereços que acionam a publicação
//   API_URL, WEB_URL        endereços públicos da homologação
//   WEB_IMAGE               resultado da montagem da imagem da retaguarda (sem 'success', ela não é publicada)
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { notSent, reasonOf, until } from './retry.mjs';
import { apiSourceId, webSourceId } from './source-id.mjs';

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
    const response = await request(url, { signal: AbortSignal.timeout(10_000) });
    return response.ok ? ((await response.json()).version ?? null) : undefined;
  } catch {
    return undefined;
  }
}

/** Publica [name] e confere a versão em [url] (a verificação de saúde). */
export async function deploy({ name, url, deployUrl, expected, request = fetch, log = console.log, timing = {}, checkTiming = {} }) {
  if ((await liveVersion(url, request)) === expected) {
    log(`${name}: nada mudou, a versão no ar já é esta.`);
    return true;
  }
  const sent = await trigger(name, deployUrl, { request, log, timing });
  if (sent === 'refused' || sent === 'unreachable') return false;
  const ok = await until(async () => ((await liveVersion(url, request)) === expected ? true : undefined), {
    timeoutMs: 8 * MINUTE, everyMs: 10_000, ...checkTiming,
  });
  log(ok ? `${name}: versão nova no ar.` : `${name}: a versão nova não subiu no prazo. Veja o Deployment History no EasyPanel.`);
  return ok === true;
}

async function main() {
  const { DEPLOY_API, DEPLOY_WEB, API_URL, WEB_URL, WEB_IMAGE } = process.env;
  if (!DEPLOY_API) {
    console.log('::notice::Homologação ainda não configurada: publicação ignorada.');
    return;
  }
  const root = resolve(fileURLToPath(import.meta.url), '../../..');
  // A API primeiro: a retaguarda nova pode precisar dela. Se não subir, a retaguarda fica como está.
  if (!(await deploy({ name: 'API', url: `${API_URL}/health`, deployUrl: DEPLOY_API, expected: apiSourceId(root) }))) {
    process.exitCode = 1;
    return;
  }
  if (!DEPLOY_WEB) {
    console.log('::notice::Retaguarda sem publicação automática: publique à mão no EasyPanel.');
    return;
  }
  if (WEB_IMAGE !== 'success') {
    console.log('::warning::A imagem da retaguarda não ficou pronta: ela continua na versão anterior.');
    return;
  }
  if (!(await deploy({ name: 'Retaguarda', url: `${WEB_URL}/api/health`, deployUrl: DEPLOY_WEB, expected: webSourceId(root) }))) process.exitCode = 1;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) await main();
