import { pbkdf2, randomBytes, timingSafeEqual } from 'node:crypto';
import { promisify } from 'node:util';

const pbkdf2Async = promisify(pbkdf2);

/** Rodadas do PBKDF2. O PDV confere o PIN em Dart: este número fica perto de 1 s lá. */
export const PIN_ITERATIONS = 210_000;

/** Complexidade do PIN pelo perfil da pessoa (vale a mais forte dos perfis dela). */
export type PinComplexity = 'simple' | 'medium' | 'strong';

/** Erro do catálogo de cada nível, para a mensagem dizer a regra certa. */
export const PIN_ERROR: Record<PinComplexity, string> = { simple: 'FA641', medium: 'FA965', strong: 'FA642' };

const isSequence = (digits: number[]) => {
  const steps = digits.slice(1).map((digit, index) => digit - digits[index]);
  return steps.every((step) => step === 1) || steps.every((step) => step === -1);
};

/**
 * PIN aceito pela complexidade:
 *   * simples: de 1 a 6 números quaisquer (o PIN só serve para vender);
 *   * médio: de 4 a 6 números, sem todos iguais (1111) e sem sequência (1234, 9876);
 *   * forte: 6 números, sem repetir número e sem sequência (e diferente dos últimos, conferido à parte).
 */
export function isAcceptablePin(pin: unknown, complexity: PinComplexity = 'medium'): pin is string {
  if (typeof pin !== 'string') return false;
  if (complexity === 'simple') return /^\d{1,6}$/.test(pin);
  if (complexity === 'strong') {
    if (!/^\d{6}$/.test(pin)) return false;
    const digits = [...pin].map(Number);
    return new Set(digits).size === digits.length && !isSequence(digits);
  }
  if (!/^\d{4,6}$/.test(pin)) return false;
  const digits = [...pin].map(Number);
  if (digits.every((digit) => digit === digits[0])) return false;
  return !isSequence(digits);
}

/** Confere o PIN contra um hash guardado (para não repetir os últimos). Formato desconhecido não confere. */
export async function pinMatches(pin: string, hash: string): Promise<boolean> {
  const [scheme, iterations, saltText, digestText] = hash.split('$');
  if (scheme !== 'pbkdf2-sha256' || !saltText || !digestText) return false;
  const rounds = Number(iterations);
  if (!Number.isInteger(rounds) || rounds < 100_000 || rounds > 5_000_000) return false;
  const expected = Buffer.from(digestText, 'base64');
  const actual = await pbkdf2Async(pin, Buffer.from(saltText, 'base64'), rounds, expected.length, 'sha256');
  return actual.length === expected.length && timingSafeEqual(actual, expected);
}

/** Formato: pbkdf2-sha256$rodadas$sal$hash (sal e hash em base64). O PDV confere o mesmo formato. */
export async function hashPin(pin: string, salt = randomBytes(16)): Promise<string> {
  const hash = await pbkdf2Async(pin, salt, PIN_ITERATIONS, 32, 'sha256');
  return `pbkdf2-sha256$${PIN_ITERATIONS}$${salt.toString('base64')}$${hash.toString('base64')}`;
}
