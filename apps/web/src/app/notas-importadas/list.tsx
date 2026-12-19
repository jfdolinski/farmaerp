"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText } from "../vendas/labels";
import { documentText, ENTRY_KINDS, KIND_LABELS } from "./labels";

export interface ImportedNoteRow {
  id: string;
  branch_id: string;
  branch_name: string;
  counterpart_branch_name: string | null;
  kind: string;
  series: number;
  number: string;
  emitted_at: string;
  party_document: string | null;
  party_name: string | null;
  supplier_id: string | null;
  total: string;
  item_count: number;
  canceled_at: string | null;
}

const kindText = (row: ImportedNoteRow) => KIND_LABELS[row.kind] ?? row.kind;

const COLUMNS: DataTableColumn<ImportedNoteRow>[] = [
  {
    id: "number",
    label: "Nota",
    text: (row) => `NF-e ${row.series}/${row.number}${row.canceled_at ? " Cancelada" : ""}`,
    sort: (row) => Number(row.number),
    render: (row) => (
      <>
        <Link href={`/notas-importadas/${row.id}`}>
          NF-e {row.series}/{row.number}
        </Link>
        {row.canceled_at && <small className={styles.warning}> Cancelada</small>}
      </>
    ),
  },
  { id: "emitted_at", label: "Emissão", text: (row) => dateTimeText(row.emitted_at), sort: (row) => row.emitted_at },
  { id: "kind", label: "Natureza", text: kindText, sort: kindText },
  { id: "direction", label: "Entrada ou saída", text: (row) => (ENTRY_KINDS.has(row.kind) ? "Entrada" : "Saída"), sort: (row) => (ENTRY_KINDS.has(row.kind) ? 0 : 1) },
  { id: "branch", label: "Filial", text: (row) => row.branch_name, sort: (row) => row.branch_name },
  { id: "counterpart", label: "Outra filial", hidden: true, text: (row) => row.counterpart_branch_name ?? "", sort: (row) => row.counterpart_branch_name ?? "" },
  { id: "party", label: "Outra parte", text: (row) => row.party_name ?? "", sort: (row) => row.party_name ?? "" },
  { id: "party_document", label: "CNPJ ou CPF", text: (row) => documentText(row.party_document), sort: (row) => row.party_document ?? "" },
  { id: "items", label: "Itens", numeric: true, text: (row) => String(row.item_count), sort: (row) => row.item_count },
  { id: "total", label: "Total", numeric: true, text: (row) => brl(row.total), sort: (row) => Number(row.total) },
];

/** As NF-e de estoque importadas na tabela padrão. */
export function ImportedNoteTable({ rows, userId, resetKey }: { rows: ImportedNoteRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.notas-importadas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "emitted_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["nota", "notas"]}
      emptyText="Nenhuma nota importada no período."
    />
  );
}
