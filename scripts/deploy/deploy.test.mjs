import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { deploy as publish, trigger } from './deploy-homologation.mjs';
import { outcomeOf } from './publish-with-retry.mjs';
import { API_SOURCES, WEB_SOURCES, apiSourceId, webSourceId } from './source-id.mjs';

const fast = { timeoutMs: 50, everyMs: 1 };
const log = () => {};
const networkError = (code) => Object.assign(new TypeError('fetch failed'), { cause: { code } });
const health = (version) => ({ ok: true, status: 200, json: async () => ({ status: 'ok', version }) });

/** Servidor de mentira: cada pedido de publicação consome uma resposta; o /health diz a versão no ar. */
function server({ answers, live = 'velha', after = 'nova' }) {
  const state = { live, posts: 0 };
  state.request = async (url, options = {}) => {
    if (options.method !== 'POST') return health(state.live);
    state.posts += 1;
    const answer = answers.shift() ?? { ok: true, status: 200 };
    if (answer instanceof Error) {
      if (answer.arrived) state.live = after;
      throw answer;
    }
    if (answer.ok) state.live = after;
    return answer;
  };
  return state;
}
const deploy = (s) => publish({ name: 'API', url: 'http://api/health', deployUrl: 'http://painel', expected: 'nova', request: s.request, log, timing: fast, checkTiming: fast });

test('conexão que não abre: insiste até acionar e confere a versão nova', async () => {
  const s = server({ answers: [networkError('UND_ERR_CONNECT_TIMEOUT'), networkError('ECONNREFUSED'), { ok: false, status: 502 }] });
  assert.equal(await deploy(s), true);
  assert.equal(s.posts, 4);
});

test('pedido que chegou mas ficou sem resposta não é repetido: a conferência decide', async () => {
  const s = server({ answers: [Object.assign(networkError('UND_ERR_HEADERS_TIMEOUT'), { arrived: true })] });
  assert.equal(await deploy(s), true);
  assert.equal(s.posts, 1);
});

test('nada mudou na API: não publica de novo', async () => {
  const s = server({ answers: [], live: 'nova' });
  assert.equal(await deploy(s), true);
  assert.equal(s.posts, 0);
});

test('acionou, mas a versão antiga continua no ar: falha', async () => {
  const s = server({ answers: [], after: 'velha' });
  assert.equal(await deploy(s), false);
});

test('servidor fora o tempo todo ou endereço recusado: falha', async () => {
  assert.equal(await trigger('API', 'x', { request: async () => { throw networkError('UND_ERR_CONNECT_TIMEOUT'); }, log, timing: fast }), 'unreachable');
  const s = server({ answers: [{ ok: false, status: 404 }] });
  assert.equal(await deploy(s), false);
  assert.equal(s.posts, 1);
});

test('o log não mostra o endereço de publicação', async () => {
  const lines = [];
  await trigger('API', 'http://painel/segredo', { request: async () => { throw networkError('ENOTFOUND'); }, log: (l) => lines.push(l), timing: fast });
  assert.ok(lines.length > 0);
  assert.ok(!lines.join().includes('segredo'));
});

test('envio da versão: repete sem resposta, para na recusa e aceita a já publicada pelo envio perdido', () => {
  assert.equal(outcomeOf({ code: 0, errors: '' }, false), 'ok');
  assert.equal(outcomeOf({ code: 1, errors: 'TypeError: fetch failed' }, false), undefined);
  assert.equal(outcomeOf({ code: 1, errors: 'A central recusou a versão 0.2.1: 502  ' }, false), undefined);
  assert.equal(outcomeOf({ code: 1, errors: 'A central recusou a versão 0.2.1: 401 FA876' }, false), 'fail');
  assert.equal(outcomeOf({ code: 1, errors: 'A central recusou a versão 0.2.1: 409 FA874' }, false), 'fail');
  assert.equal(outcomeOf({ code: 1, errors: 'A central recusou a versão 0.2.1: 409 FA874' }, true), 'ok');
});

test('impressão digital: muda com o código, não com o que é gerado', () => {
  const root = mkdtempSync(join(tmpdir(), 'source-id-'));
  try {
    for (const source of [...API_SOURCES, ...WEB_SOURCES]) {
      const file = /\.json$/.test(source) ? source : `${source}/a.txt`;
      mkdirSync(join(root, dirname(file)), { recursive: true });
      writeFileSync(join(root, file), source);
    }
    const before = apiSourceId(root);
    const webBefore = webSourceId(root);
    mkdirSync(join(root, 'apps/api/node_modules/x'), { recursive: true });
    writeFileSync(join(root, 'apps/api/node_modules/x/i.js'), '1');
    mkdirSync(join(root, 'apps/api/dist'));
    writeFileSync(join(root, 'apps/api/dist/main.js'), '1');
    assert.equal(apiSourceId(root), before);
    writeFileSync(join(root, 'db/migrations/9999.sql'), 'SELECT 1');
    assert.notEqual(apiSourceId(root), before);
    // Mudança só no banco não republica a retaguarda; na tela, só ela.
    assert.equal(webSourceId(root), webBefore);
    const api = apiSourceId(root);
    writeFileSync(join(root, 'apps/web/page.tsx'), '1');
    assert.notEqual(webSourceId(root), webBefore);
    assert.equal(apiSourceId(root), api);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
