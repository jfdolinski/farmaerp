"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateTimeText } from "../vendas/labels";
import { type CountRow, STATUS_LABELS } from "./labels";

const statusText = (row: CountRow) => STATUS_LABELS[row.status] ?? row.status;
const resultText = (row: CountRow) => (row.totals ? `${row.totals.raised} acrescentado(s), ${row.totals.lowered} baixado(s), ${row.totals.zeroed} zerado(s)` : "");

const COLUMNS: DataTableColumn<CountRow>[] = [
  { id: "branch", label: "Filial", text: (row) => row.branch_name, sort: (row) => row.branch_name },
  { id: "note", label: "Observação", text: (row) => row.note ?? "", sort: (row) => row.note ?? "" },
  { id: "cutoff_at", label: "Corte", text: (row) => dateTimeText(row.cutoff_at), sort: (row) => row.cutoff_at },
  { id: "status", label: "Situação", text: statusText, sort: statusText },
  { id: "item_count", label: "Linhas contadas", numeric: true, text: (row) => row.item_count.toLocaleString("pt-BR"), sort: (row) => row.item_count },
  { id: "result", label: "Resultado", text: resultText, sort: resultText },
  { id: "created_by", label: "Aberto por", hidden: true, text: (row) => row.created_by_name ?? "", sort: (row) => row.created_by_name ?? "" },
  { id: "applied_by", label: "Aplicado por", hidden: true, text: (row) => row.applied_by_name ?? "", sort: (row) => row.applied_by_name ?? "" },
  {
    id: "open",
    label: "Abrir",
    text: (row) => (row.can_change ? "Continuar" : "Ver"),
    sort: (row) => (row.can_change ? 0 : 1),
    render: (row) => <Link href={`/inventario/${row.id}`}>{row.can_change ? "Continuar" : "Ver"}</Link>,
  },
];

/** Os inventários na tabela padrão. */
export function CountTable({ rows, userId }: { rows: CountRow[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.inventarios.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "cutoff_at", desc: true }}
      itemLabel={["inventário", "inventários"]}
      emptyText="Nenhum inventário ainda."
    />
  );
}
