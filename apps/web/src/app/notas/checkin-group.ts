/** Conferência em grupo e volumes da nota (lógica sem tela). */

/** O que a seleção precisa saber de cada nota da entrada. */
export interface GroupCandidate {
  id: string;
  branch_id: string;
  emitter_cnpj: string;
  number: number;
  for_entry: boolean;
  pending_count: number;
  confirmation: string;
  confirmation_required?: boolean;
  cancelled_at: string | null;
  checkin_status: "divergent" | "done" | "accepted" | null;
}

export const GROUP_MAX = 30;

/** Só os dígitos e letras da chave lida (o leitor ou a digitação podem trazer espaços e pontos). */
export function keyOf(text: string): string {
  return text.toUpperCase().replace(/[^0-9A-Z]/g, "");
}

/**
 * Por que a nota não entra no grupo (nulo: entra). As mesmas regras do banco, ditas antes para a
 * pessoa não montar um grupo que vai ser recusado.
 */
export function groupProblem(selected: GroupCandidate[], row: GroupCandidate): string | null {
  const note = `A nota ${row.number}`;
  if (selected.some((item) => item.id === row.id)) return `${note} já está no grupo.`;
  if (!row.for_entry) return `${note} não está mais em conferência.`;
  if (row.cancelled_at) return `${note} foi cancelada pelo emitente.`;
  if (row.checkin_status === "done" || row.checkin_status === "accepted") return `${note} já foi conferida.`;
  if (row.pending_count > 0) {
    return `${note} tem ${row.pending_count === 1 ? "1 produto sem ligação" : `${row.pending_count} produtos sem ligação`}. Ligue os produtos antes de conferir em grupo.`;
  }
  // Como no banco: só trava a nota que exige a confirmação (baixada da Sefaz) ou com XML diferente do autorizado.
  if (row.confirmation !== "confirmed" && (row.confirmation_required === true || row.confirmation === "mismatch")) {
    return `${note} ainda espera a confirmação da Sefaz.`;
  }
  const first = selected[0];
  if (first && first.emitter_cnpj !== row.emitter_cnpj) return `${note} é de outro fornecedor. O grupo só aceita notas do mesmo fornecedor.`;
  if (first && first.branch_id !== row.branch_id) return `${note} é de outra filial.`;
  if (selected.length >= GROUP_MAX) return `O grupo aceita até ${GROUP_MAX} notas.`;
  return null;
}

/** Volumes das notas de um recebimento: a soma das que informam e quantas não informam. */
export interface InvoiceVolumes {
  expected: number | null;
  unknown: number;
}

/** "nas notas: 10 (faltam 2)", "nas notas: 10 (2 a mais)", "nas notas: 10" ou "notas sem volumes informados". */
export function volumesComparison(received: number, invoices: InvoiceVolumes | null | undefined): string {
  if (!invoices) return "";
  const missing = invoices.unknown === 0 ? "" : invoices.unknown === 1 ? "1 nota sem volumes informados" : `${invoices.unknown} notas sem volumes informados`;
  if (invoices.expected === null) return missing;
  const expected = Number(invoices.expected);
  const base = `nas notas: ${expected}`;
  if (missing) return `${base} + ${missing}`;
  if (received === expected) return `${base} (confere)`;
  return received < expected ? `${base} (faltam ${expected - received})` : `${base} (${received - expected} a mais)`;
}

/** O recebido não bate com o que as notas dizem (só quando todas informam os volumes). */
export function volumesDiffer(received: number, invoices: InvoiceVolumes | null | undefined): boolean {
  return !!invoices && invoices.unknown === 0 && invoices.expected !== null && Number(invoices.expected) !== received;
}
