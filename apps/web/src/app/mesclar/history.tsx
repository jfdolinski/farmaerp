"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { kindLabel, type MergeCounts } from "./kinds";

export interface MergeHistory {
  id: string;
  kind: string;
  kept_name: string;
  merged: { id: string; name: string }[];
  counts: Omit<MergeCounts, "kept" | "merged">;
  merged_by: string;
  merged_at: string;
}

const when = (iso: string) =>
  new Date(iso).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", day: "2-digit", month: "2-digit", year: "numeric", hour: "2-digit", minute: "2-digit" });
const mergedText = (item: MergeHistory) => item.merged.map((m) => m.name).join(", ");
const affected = (item: MergeHistory) => (item.kind === "customer_group" ? item.counts.customers : item.counts.products);

const COLUMNS: DataTableColumn<MergeHistory>[] = [
  { id: "merged_at", label: "Quando", text: (item) => when(item.merged_at), sort: (item) => item.merged_at },
  { id: "kind", label: "Tipo", text: (item) => kindLabel(item.kind), sort: (item) => kindLabel(item.kind) },
  { id: "kept", label: "Ficou", text: (item) => item.kept_name, sort: (item) => item.kept_name },
  { id: "merged", label: "Juntados", text: mergedText, sort: mergedText },
  {
    id: "affected",
    label: "Produtos ou clientes",
    numeric: true,
    text: (item) => (item.kind === "customer_group" ? `${item.counts.customers} clientes` : String(item.counts.products)),
    sort: (item) => Number(affected(item)) || 0,
  },
  { id: "merged_by", label: "Quem", text: (item) => item.merged_by, sort: (item) => item.merged_by },
];

/** As últimas mesclagens na tabela padrão. */
export function MergeHistoryTable({ rows, userId }: { rows: MergeHistory[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.mesclagens.${userId}`}
      rowKey={(item) => item.id}
      defaultSort={{ id: "merged_at", desc: true }}
      itemLabel={["mesclagem", "mesclagens"]}
      emptyText="Nenhuma mesclagem ainda."
    />
  );
}
