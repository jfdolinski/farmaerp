// Códigos de pagamento de teste, montados por um cálculo à parte do que está no banco.
const mod10 = (digits) => {
  let total = 0;
  [...digits].reverse().forEach((c, i) => {
    const product = Number(c) * (i % 2 === 0 ? 2 : 1);
    total += product > 9 ? product - 9 : product;
  });
  return (10 - (total % 10)) % 10;
};
export const mod11Rest = (digits) => [...digits].reverse().reduce((sum, c, i) => sum + Number(c) * (2 + (i % 8)), 0) % 11;
const utilityDigit = (digits, identifier) => {
  if (identifier === '6' || identifier === '7') return mod10(digits);
  const rest = mod11Rest(digits);
  return rest < 2 ? 0 : 11 - rest;
};

/** Boleto de banco: valor em reais, vencimento aaaa-mm-dd (ou null) e o campo livre. */
export function boleto({ amount = 0, due = null, bank = '341', free = String(Date.now()) } = {}) {
  const factor = due === null ? '0000' : String(1000 + Math.round((Date.parse(`${due}T00:00:00Z`) - Date.UTC(2025, 1, 22)) / 86_400_000)).padStart(4, '0');
  const start = `${bank}9`;
  const field = free.slice(-25).padStart(25, '0');
  const tail = `${factor}${String(Math.round(amount * 100)).padStart(10, '0')}${field}`;
  const rest = mod11Rest(start + tail);
  const digit = [0, 1, 10].includes(rest) ? 1 : 11 - rest;
  const fields = [start + field.slice(0, 5), field.slice(5, 15), field.slice(15)];
  return {
    barcode: `${start}${digit}${tail}`,
    line: `${fields.map((f) => `${f.slice(0, 5)}.${f.slice(5)}${mod10(f)}`).join(' ')} ${digit} ${tail.slice(0, 14)}`,
  };
}

/** Conta de consumo ou guia: segmento, identificador do valor, empresa e o campo livre. */
export function utility({ amount = 0, segment = '3', identifier = '6', company = '0048', free = '1' } = {}) {
  const start = `8${segment}${identifier}`;
  const tail = `${String(Math.round(amount * 100)).padStart(11, '0')}${company}`.padEnd(15 + (company.length - 4), '0');
  const full = tail + free.slice(0, 40 - tail.length).padEnd(40 - tail.length, '0');
  const barcode = `${start}${utilityDigit(start + full, identifier)}${full}`;
  const line = [0, 1, 2, 3].map((i) => barcode.slice(i * 11, i * 11 + 11)).map((b) => `${b}-${utilityDigit(b, identifier)}`).join(' ');
  return { barcode, line };
}
