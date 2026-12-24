import type { FocusEvent } from "react";

/**
 * Formatação dos campos com decimal da retaguarda, ao sair do campo: vírgula decimal, sem separador de
 * milhar e com as casas fixas do campo (dinheiro e percentual com 2; custo com 2 a 6; quantidade e
 * fracionamento só com as casas digitadas, até 3). O valor nunca é arredondado: com mais casas do que
 * o campo aceita, ou com texto que não é número, fica como está, para a validação do campo avisar.
 * Vazio continua vazio. Lê do jeito das telas: com vírgula, o ponto é milhar; sem vírgula, o ponto é
 * a vírgula decimal (1.234,5 e 1234.5 são o mesmo número).
 */
export interface DecimalPlaces {
  /** Casas sempre mostradas (completa com zeros). */
  min: number;
  /** Casas aceitas: com mais, o valor fica como foi digitado. */
  max: number;
  /** Aceita o sinal de menos (latitude e longitude). */
  signed?: boolean;
}

export const MONEY: DecimalPlaces = { min: 2, max: 2 };
/** Diferença em dinheiro: aceita o sinal de menos. */
export const SIGNED_MONEY: DecimalPlaces = { min: 2, max: 2, signed: true };
export const PERCENT: DecimalPlaces = { min: 2, max: 2 };
/** Percentual que aceita até 4 casas (regras de produto). */
export const PERCENT_4: DecimalPlaces = { min: 2, max: 4 };
/** Custo: 2 casas no mínimo, até 6. */
export const COST: DecimalPlaces = { min: 2, max: 6 };
/** Quantidade e fracionamento: só as casas digitadas, até 3 ("2" fica "2"). */
export const QUANTITY: DecimalPlaces = { min: 0, max: 3 };
/** Número livre (fator, horas, sensibilidade): só as casas digitadas. */
export const PLAIN: DecimalPlaces = { min: 0, max: 6 };
/** Latitude e longitude: com sinal, até 8 casas. */
export const COORDINATE: DecimalPlaces = { min: 0, max: 8, signed: true };

/** O texto formatado; o próprio texto quando vazio, inválido ou com casas demais. */
export function formatDecimalText(raw: string, places: DecimalPlaces): string {
  const text = raw.trim();
  if (text === "") return "";
  const negative = text.startsWith("-");
  if (negative && !places.signed) return raw;
  const body = negative ? text.slice(1) : text;
  let integer: string;
  let fraction: string;
  if (body.includes(",")) {
    const match = /^(\d{1,3}(?:\.\d{3})+|\d*),(\d*)$/.exec(body);
    if (!match) return raw;
    integer = match[1].replaceAll(".", "");
    fraction = match[2];
  } else {
    const match = /^(\d*)(?:\.(\d*))?$/.exec(body);
    if (!match) return raw;
    integer = match[1];
    fraction = match[2] ?? "";
  }
  if (integer === "" && fraction === "") return raw;
  if (fraction.length > places.max) return raw;
  integer = integer.replace(/^0+(?=\d)/, "") || "0";
  const digits = Math.max(places.min, fraction.length);
  const decimals = digits > 0 ? `,${fraction.padEnd(digits, "0")}` : "";
  const sign = negative && /[1-9]/.test(integer + fraction) ? "-" : "";
  return `${sign}${integer}${decimals}`;
}

/** onBlur de campo não controlado (defaultValue): troca o texto do próprio campo. */
export function formatDecimalOnBlur(places: DecimalPlaces) {
  return (event: FocusEvent<HTMLInputElement>) => {
    const input = event.currentTarget;
    const next = formatDecimalText(input.value, places);
    if (next !== input.value) input.value = next;
  };
}
