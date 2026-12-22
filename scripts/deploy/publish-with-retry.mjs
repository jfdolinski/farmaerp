// Envia a versão com scripts/release/publish-release.mjs, insistindo enquanto a central não atende.
// Mesmos argumentos e variáveis dele.
import { spawn } from 'node:child_process';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { until } from './retry.mjs';

const script = resolve(fileURLToPath(import.meta.url), '../../release/publish-release.mjs');

function publish(args) {
  return new Promise((done) => {
    const child = spawn(process.execPath, [script, ...args], { stdio: ['ignore', 'inherit', 'pipe'] });
    let errors = '';
    child.stderr.on('data', (chunk) => {
      errors += chunk;
      process.stderr.write(chunk);
    });
    child.on('close', (code) => done({ code, errors }));
  });
}

/** O que fazer com o resultado: 'ok', 'fail' ou undefined (tentar de novo). [lost]: um envio anterior ficou sem resposta. */
export function outcomeOf({ code, errors }, lost) {
  if (code === 0) return 'ok';
  // Já publicada depois de um envio sem resposta: foi aquele que chegou.
  if (/FA874/.test(errors)) return lost ? 'ok' : 'fail';
  // Sem resposta, ou o proxy sem a API atrás (publicação em andamento).
  if (/fetch failed|recusou a versão \S+ 50[0234]/.test(errors)) return undefined;
  return 'fail';
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  let lost = false;
  const result = await until(async () => {
    const attempt = await publish(process.argv.slice(2));
    const outcome = outcomeOf(attempt, lost);
    if (outcome === undefined) {
      lost ||= !/CONNECT_TIMEOUT|ECONNREFUSED/.test(attempt.errors);
      console.log('A central não atendeu: nova tentativa em 30 segundos.');
    }
    return outcome;
  }, { timeoutMs: 10 * 60_000, everyMs: 30_000 });
  if (result !== 'ok') process.exitCode = 1;
}
