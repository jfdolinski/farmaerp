/** Tirar uma nota da tela de entrada: só nota ainda não lançada e não cancelada pela farmácia. */
export function canDiscard(row: { status: string }) {
  return row.status === "review" || row.status === "not_postable";
}

/** "Nota 123 de Distribuidora X". */
export function discardTitle(row: { number: number; supplier_name: string }) {
  return `Nota ${row.number} de ${row.supplier_name}`;
}
