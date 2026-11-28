import { lookup } from 'node:dns/promises';
import { isIP } from 'node:net';
import { AppError } from '../observability/app-error.js';

/**
 * Servidor de e-mail só na internet: nome ou endereço que aponte para a rede interna da central
 * (localhost, IP privado, de link local, da faixa de operadora) é recusado (FA627), para o cadastro
 * do e-mail não servir para sondar a VPS. Só o teste, com os servidores falsos locais, libera.
 */
const testPlain = () => process.env.MAIL_TEST_PLAIN === '1' && process.env.NODE_ENV !== 'production';

function ipv4Internal(address: string): boolean {
  const [a, b] = address.split('.').map(Number);
  return (
    a === 0 || a === 10 || a === 127 || (a === 100 && b >= 64 && b <= 127) || (a === 169 && b === 254) ||
    (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 198 && (b === 18 || b === 19)) || a >= 224
  );
}

/** Endereço IP da rede interna (IPv4 ou IPv6, incluindo IPv4 mapeado em IPv6). */
export function isInternalAddress(address: string): boolean {
  const kind = isIP(address);
  if (kind === 4) return ipv4Internal(address);
  if (kind !== 6) return true;
  const lower = address.toLowerCase();
  const mapped = /^::ffff:(\d+\.\d+\.\d+\.\d+)$/.exec(lower);
  if (mapped) return ipv4Internal(mapped[1]);
  return lower === '::' || lower === '::1' || /^f[cd]/.test(lower) || /^fe[89ab]/.test(lower) || /^ff/.test(lower);
}

/** Nome que nunca é da internet: localhost, sem ponto, ou terminado em nome local. */
export function isInternalName(host: string): boolean {
  const name = host.toLowerCase().replace(/\.$/, '');
  if (isIP(name)) return isInternalAddress(name);
  return !name.includes('.') || /(^|\.)(localhost|local|internal|lan|home|intranet)$/.test(name);
}

/** Na hora de salvar: recusa nome ou IP interno escrito direto. */
export function assertMailHostName(host: string): void {
  if (!testPlain() && isInternalName(host)) throw new AppError('FA627');
}

/**
 * Na hora de conectar: o nome também não pode resolver para a rede interna. Devolve o endereço já
 * conferido, para a conexão ir nele (o nome segue para o TLS), sem o DNS trocar a resposta no meio.
 */
export async function resolvePublicMailHost(host: string, resolve: typeof lookup = lookup): Promise<string> {
  if (testPlain()) return host;
  if (isInternalName(host)) throw new AppError('FA627');
  const addresses = await resolve(host, { all: true }).catch(() => [] as { address: string }[]);
  if (addresses.length === 0) throw new AppError('FA626');
  if (addresses.some((entry) => isInternalAddress(entry.address))) throw new AppError('FA627');
  return addresses[0].address;
}
