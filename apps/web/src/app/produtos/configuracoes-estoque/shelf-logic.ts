// Lógica da aba Faceamento e financiamento. Sem React: testada em shelf-logic.test.mjs.

export interface ShelfProduct {
  id: string;
  code: number;
  name: string;
  department: string | null;
  category: string | null;
  subcategory: string | null;
  curve: string | null;
  minimum: number;
  maximum: number;
  locked: boolean;
  financing: number;
  facing: number;
  /** Último dia em que valem (aaaa-mm-dd); nulo não vence. Ausentes na API anterior. */
  financingUntil?: string | null;
  facingUntil?: string | null;
  financingExpired?: boolean;
  facingExpired?: boolean;
  stock: number;
}

export interface ShelfList {
  total: number;
  canManage: boolean;
  products: ShelfProduct[];
}

/** O que foi digitado em cada produto, com o valor gravado quando a digitação começou. */
export interface ShelfDraft {
  facing: string;
  financing: string;
  was: { facing: number; financing: number };
}
export type ShelfDrafts = Record<string, ShelfDraft>;
export type ShelfField = "facing" | "financing";

/** O banco grava até 500 produtos por vez, tudo ou nada. */
export const MAX_SHELF_ITEMS = 500;

const amount = (value: string): number | null => (/^\d{1,7}$/.test(value.trim() || "0") ? Number(value.trim() || "0") : null);

/** O que o campo mostra: o digitado ou o gravado. */
export const fieldText = (row: ShelfProduct, drafts: ShelfDrafts, field: ShelfField): string => drafts[row.id]?.[field] ?? String(row[field]);
export const fieldProblem = (value: string): string | null => (amount(value) === null ? "Número inteiro de 0 a 9.999.999." : null);

/** Troca um campo em um ou mais produtos. Quem volta ao valor gravado sai das alterações. */
export function setField(drafts: ShelfDrafts, rows: ShelfProduct[], field: ShelfField, value: string): ShelfDrafts {
  const next = { ...drafts };
  for (const row of rows) {
    const current = next[row.id] ?? { facing: String(row.facing), financing: String(row.financing), was: { facing: row.facing, financing: row.financing } };
    const draft = { ...current, [field]: value };
    if (amount(draft.facing) === draft.was.facing && amount(draft.financing) === draft.was.financing) delete next[row.id];
    else next[row.id] = draft;
  }
  return next;
}

/** O que vai para a gravação, ou o que falta arrumar. */
export function shelfItems(drafts: ShelfDrafts): { items: { productId: string; facing: number; financing: number }[] } | { problem: string } {
  const items = Object.entries(drafts).map(([productId, draft]) => ({ productId, facing: amount(draft.facing), financing: amount(draft.financing) }));
  const bad = items.filter((item) => item.facing === null || item.financing === null).length;
  if (bad > 0) return { problem: `${bad === 1 ? "Um produto está" : `${bad} produtos estão`} com valor inválido. Use números inteiros de 0 a 9.999.999.` };
  if (items.length > MAX_SHELF_ITEMS) return { problem: `São ${items.length} produtos alterados. Grave até ${MAX_SHELF_ITEMS} por vez.` };
  return { items: items as { productId: string; facing: number; financing: number }[] };
}

/** Departamentos, categorias e subcategorias numa caixa só, com o caminho por extenso. */
export function categoryChoices(categories: { id: string; parent_id: string | null; name: string }[]): { id: string; label: string }[] {
  const byId = new Map(categories.map((row) => [row.id, row]));
  const path = (id: string): string => {
    const row = byId.get(id);
    if (!row) return "";
    return row.parent_id && byId.has(row.parent_id) ? `${path(row.parent_id)} › ${row.name}` : row.name;
  };
  return categories.map((row) => ({ id: row.id, label: path(row.id) })).sort((x, y) => x.label.localeCompare(y.label, "pt-BR"));
}
