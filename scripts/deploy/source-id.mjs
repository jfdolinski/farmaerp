// Impressão digital do código que vai na imagem da API: a mesma conta aqui no CI e dentro do
// Dockerfile. A API devolve a dela no /health, e a publicação só termina quando as duas batem.
//   node scripts/deploy/source-id.mjs [pasta raiz]
import { createHash } from 'node:crypto';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

/** Tudo o que o Dockerfile da API copia (mudou aqui, muda lá: o teste das imagens confere). */
export const API_SOURCES = [
  'package.json',
  'package-lock.json',
  'apps/api',
  'apps/web/package.json',
  'db/package.json',
  'db/scripts',
  'db/migrations',
  'db/seeds',
  'db/bootstrap/sql',
  'packages/error-catalog',
  'packages/fiscal-js',
];

// Fora da conta: o que é gerado na máquina e o que o .dockerignore deixa de fora.
const SKIPPED = new Set(['node_modules', 'coverage', '.next', '.env']);
const isBuilt = (path) => path === 'apps/api/dist' || path === 'packages/error-catalog/dist' || path.endsWith('.tsbuildinfo');

function filesOf(root, path) {
  if (!statSync(join(root, path)).isDirectory()) return [path];
  return readdirSync(join(root, path))
    .filter((name) => !SKIPPED.has(name) && !isBuilt(`${path}/${name}`))
    .flatMap((name) => filesOf(root, `${path}/${name}`));
}

export function apiSourceId(root) {
  const hash = createHash('sha256');
  for (const path of API_SOURCES.flatMap((source) => filesOf(root, source)).sort()) {
    hash.update(`${path}\0`).update(readFileSync(join(root, path))).update('\0');
  }
  return hash.digest('hex').slice(0, 16);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  console.log(apiSourceId(process.argv[2] ?? resolve(fileURLToPath(import.meta.url), '../../..')));
}
