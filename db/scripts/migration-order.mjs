// Confere a ordem das migrations, sem banco. A homologação já aplicou as da main e recusa uma nova com
// número menor ou igual ao da última (checkOrder, em lib.mjs): a API não sobe. O banco do CI nasce do
// zero, onde qualquer ordem dá certo, então os outros testes não veem o erro.
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const DIR = 'db/migrations/';
/** Quantas entradas da main olhar para trás: uma migration fora de ordem segue barrando até ser renumerada. */
const HISTORY = 40;

const numberOf = (name) => Number(name.slice(0, 4));

/**
 * [snapshots]: nomes das migrations em cada versão, da mais antiga para a mais nova. Devolve as que
 * entraram com número menor ou igual ao da última que já existia e continuam na versão mais nova.
 */
export function outOfOrder(snapshots) {
  const current = new Set(snapshots.at(-1));
  const found = new Map();
  for (let i = 1; i < snapshots.length; i += 1) {
    const before = new Set(snapshots[i - 1]);
    const last = [...before].sort().at(-1);
    if (last === undefined) continue;
    for (const name of snapshots[i]) {
      if (!before.has(name) && current.has(name) && numberOf(name) <= numberOf(last)) found.set(name, last);
    }
  }
  return [...found].map(([name, last]) => ({ name, last }));
}

const git = (...args) => execFileSync('git', args, { encoding: 'utf8', cwd: path.resolve(import.meta.dirname, '../..') }).trim();
const migrationsAt = (commit) =>
  git('ls-tree', '--name-only', commit, DIR).split('\n').map((file) => file.slice(DIR.length)).filter((name) => /^\d{4}_.*\.sql$/.test(name));

function main() {
  const base = process.argv[2] ?? 'origin/main';
  const commits = git('rev-list', '--first-parent', `--max-count=${HISTORY}`, base).split('\n').reverse();
  const snapshots = [...commits, 'HEAD'].map(migrationsAt);
  const wrong = outOfOrder(snapshots);
  if (wrong.length === 0) {
    console.log(`Migrations em ordem (última: ${snapshots.at(-1).sort().at(-1)}).`);
    return;
  }
  const highest = Math.max(...snapshots.flat().map(numberOf));
  for (const { name, last } of wrong) {
    console.log(`::error file=${DIR}${name}::A migration ${name} entrou depois da ${last}, que já está na main. Renumere a partir da ${String(highest + 1).padStart(4, '0')} e atualize db/tests/conformity.test.mjs.`);
  }
  process.exitCode = 1;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main();
