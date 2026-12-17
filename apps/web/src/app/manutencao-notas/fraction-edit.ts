// Regras da edição do fracionamento na manutenção de notas. As mesmas do banco
// (app.change_purchase_item_fraction): maior que zero, até 3 casas, menor que 10.000.000.

/** Fracionamento digitado com vírgula ou ponto; null se não vale. */
export function parseFraction(raw: string): number | null {
  const text = raw.trim().replace(",", ".");
  if (!/^\d{1,7}(\.\d{1,3})?$/.test(text)) return null;
  const value = Number(text);
  return value > 0 && value < 10_000_000 ? value : null;
}

/** Quantidade que o item põe no estoque: quantidade da nota × fracionamento, com 3 casas. */
export function stockAfter(quantity: string | number, fraction: number): number {
  return Math.round(Number(quantity) * fraction * 1000) / 1000;
}

export interface EditableItem {
  id: string;
  item_number: number;
  quantity: string;
  fraction: string | null;
}

export type FractionChanges =
  | { ok: true; items: { itemId: string; fraction: number }[] }
  | { ok: false; invalid: number[] };

/**
 * Só os itens cujo fracionamento mudou. Campo vazio ou igual ao de hoje fica como está; campo
 * inválido devolve os números dos itens com problema.
 */
export function fractionChanges(items: EditableItem[], drafts: Record<string, string>): FractionChanges {
  const invalid: number[] = [];
  const changed: { itemId: string; fraction: number }[] = [];
  for (const item of items) {
    const raw = drafts[item.id];
    if (raw === undefined || raw.trim() === "") continue;
    const fraction = parseFraction(raw);
    if (fraction === null) {
      invalid.push(item.item_number);
      continue;
    }
    if (item.fraction !== null && fraction === Number(item.fraction)) continue;
    changed.push({ itemId: item.id, fraction });
  }
  return invalid.length > 0 ? { ok: false, invalid } : { ok: true, items: changed };
}

/** Fracionamento para o campo: 10.000 vira "10", 2.500 vira "2,5". */
export function fractionInput(value: string | null): string {
  if (value === null) return "";
  return String(Number(value)).replace(".", ",");
}
