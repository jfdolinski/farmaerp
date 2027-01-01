import { AppError } from '../observability/app-error.js';

const UUID =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type Body = Record<string, unknown>;

export function asBody(value: unknown): Body {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) {
    throw new AppError('FA005');
  }
  return value as Body;
}

export function requireText(body: Body, field: string, maxLength = 200): string {
  const value = body[field];
  if (
    typeof value !== 'string' ||
    value.trim() === '' ||
    value.length > maxLength
  ) {
    throw new AppError('FA005');
  }
  return value;
}

export function optionalText(
  body: Body,
  field: string,
  maxLength = 500,
): string | null {
  const value = body[field];
  if (value === undefined || value === null) {
    return null;
  }
  if (typeof value !== 'string' || value.length > maxLength) {
    throw new AppError('FA005');
  }
  return value;
}

export function requireUuid(value: unknown): string {
  if (typeof value !== 'string' || !UUID.test(value)) {
    throw new AppError('FA005');
  }
  return value;
}

/** Código de barras ou linha digitável de um boleto, como veio; vazio vale ausente. O banco confere os dígitos. */
export function paymentCode(value: unknown): string | null {
  if (value === undefined || value === null || value === '') return null;
  if (typeof value !== 'string' || value.length > 80) throw new AppError('FA443');
  return value.trim() === '' ? null : value.trim();
}

export function optionalInstant(body: Body, field: string): string | null {
  const value = body[field];
  if (value === undefined || value === null) {
    return null;
  }
  if (typeof value !== 'string' || Number.isNaN(Date.parse(value))) {
    throw new AppError('FA005');
  }
  return value;
}

export function optionalCount(body: Body, field: string): number | null {
  const value = body[field];
  if (value === undefined || value === null) {
    return null;
  }
  if (typeof value !== 'number' || !Number.isInteger(value) || value < 0) {
    throw new AppError('FA005');
  }
  return value;
}

/** Valor em reais: número de zero até 9.999.999,99, com até duas casas. */
export function requireMoney(value: unknown): number {
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0 || value > 9_999_999.99 || Number(value.toFixed(2)) !== value) {
    throw new AppError('FA005');
  }
  return value;
}
