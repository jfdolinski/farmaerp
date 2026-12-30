// Entrada confiável: textos do selo e do que falta para a nota recebê-lo. Sem React.

export const TRUSTED_LABEL = "✓ Confiável";

export interface EntryTrust {
  trusted: boolean;
  /** Entradas seguidas sem alteração que o fornecedor e cada produto precisam ter. */
  required: number;
  blocker: "cancelled" | "mismatch" | "divergence" | null;
  supplier: { clean: number; reason: string | null };
  products: number;
  products_ok: number;
  missing: { item_number: number; name: string; clean: number; reason: string | null }[];
}

const BLOCKERS: Record<string, string> = {
  cancelled: "O emitente cancelou esta nota.",
  mismatch: "O XML desta nota é diferente do autorizado pela Sefaz.",
  divergence: "A conferência desta nota não bateu.",
};

const REASONS: Record<string, string> = {
  changed: "o fracionamento foi alterado",
  divergence: "houve uma entrada com erro",
  fraction: "o fracionamento de hoje é diferente do usado antes",
  unit: "a unidade da nota é diferente da usada antes",
};

/** "7 de 10 entradas" e, quando algo interrompeu a sequência, o motivo. */
function streakText(clean: number, required: number, reason: string | null) {
  const why = reason ? REASONS[reason] : undefined;
  return `${clean} de ${required} entradas${why ? ` (${why})` : ""}`;
}

/** O que falta para a nota ser confiável, uma frase por linha. Vazio quando ela já é. */
export function trustPending(trust: EntryTrust): string[] {
  if (trust.trusted) return [];
  const { required, supplier, missing } = trust;
  return [
    ...(trust.blocker ? [BLOCKERS[trust.blocker] ?? "Esta nota tem uma pendência."] : []),
    ...(supplier.clean < required ? [`Fornecedor: ${streakText(supplier.clean, required, supplier.reason)}`] : []),
    ...missing.map((item) =>
      item.reason === "unlinked"
        ? `Item ${item.item_number}, ${item.name}: ainda sem produto ligado`
        : `Item ${item.item_number}, ${item.name}: ${streakText(item.clean, required, item.reason)}`,
    ),
  ];
}

/** "Fornecedor: 10 de 10 · Produtos: 11 de 12". */
export function trustSummary(trust: EntryTrust) {
  return `Fornecedor: ${trust.supplier.clean} de ${trust.required} · Produtos: ${trust.products_ok} de ${trust.products}`;
}
