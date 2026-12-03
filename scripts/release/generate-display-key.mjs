// Cria a chave que assina o app da tela do cliente (Android). Rode uma vez só, no seu computador:
//   node scripts/release/generate-display-key.mjs <arquivo fora do repositório>
// Depois grave no GitHub:  gh secret set CUSTOMER_DISPLAY_KEY < <arquivo>
// Guarde o arquivo: com outra chave, o Android recusa atualizar o app já instalado.
import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, relative, resolve, isAbsolute, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const target = process.argv[2] ? resolve(process.argv[2]) : null;
const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const inside = target && !relative(root, target).startsWith('..') && !isAbsolute(relative(root, target));
if (!target || inside || existsSync(target)) {
  console.error('Uso: generate-display-key.mjs <arquivo novo, fora do repositório (que é público)>');
  process.exit(1);
}
// O openssl que vem com o Git para Windows serve.
const openssl = ['openssl', 'C:/Program Files/Git/usr/bin/openssl.exe', 'C:/Program Files/Git/mingw64/bin/openssl.exe'].find((name) => {
  try {
    execFileSync(name, ['version'], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
});
if (!openssl) {
  console.error('O openssl não foi encontrado (ele vem com o Git para Windows).');
  process.exit(1);
}
const dir = mkdtempSync(join(tmpdir(), 'suri-'));
try {
  const key = join(dir, 'key.pem');
  const cert = join(dir, 'cert.pem');
  execFileSync(openssl, ['req', '-x509', '-newkey', 'rsa:4096', '-nodes', '-sha256', '-days', '10950', '-subj', '/CN=Suri Cliente',
    '-keyout', key, '-out', cert], { stdio: 'ignore', env: { ...process.env, MSYS_NO_PATHCONV: '1' } });
  writeFileSync(target, Buffer.concat([readFileSync(key), readFileSync(cert)]).toString('base64'), { flag: 'wx', mode: 0o600 });
} finally {
  rmSync(dir, { recursive: true, force: true });
}
console.log('Chave criada. Nada dela foi mostrado na tela.');
