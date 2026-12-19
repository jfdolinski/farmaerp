"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { count, fileSize, type ImportRow, moment, STATUS_LABELS } from "./labels";

const statusText = (row: ImportRow) => STATUS_LABELS[row.status] ?? row.status;
const total = (id: string, label: string, value: (row: ImportRow) => number | undefined): DataTableColumn<ImportRow> => ({
  id,
  label,
  numeric: true,
  text: (row) => count(value(row)),
  sort: (row) => value(row) ?? 0,
});

/** Arquivos enviados, com o resultado de cada um, na tabela padrão. `base` é onde fica o relatório. */
export function ImportList({ rows, base, userId }: { rows: ImportRow[]; base: string; userId: string }) {
  const columns: DataTableColumn<ImportRow>[] = [
    { id: "file", label: "Arquivo", text: (row) => row.file_name, sort: (row) => row.file_name },
    { id: "size", label: "Tamanho", numeric: true, text: (row) => fileSize(row.size_bytes), sort: (row) => Number(row.size_bytes) },
    { id: "created_at", label: "Enviado em", text: (row) => moment(row.created_at), sort: (row) => row.created_at },
    { id: "status", label: "Situação", text: statusText, sort: statusText },
    total("imported", "Importadas", (row) => row.totals?.imported),
    total("duplicate", "Repetidas", (row) => row.totals?.duplicate),
    total("ignored", "Ignoradas", (row) => row.totals?.ignored),
    total("failed", "Com problema", (row) => row.totals?.failed),
    { id: "report", label: "Relatório", text: () => "", sort: () => 0, render: (row) => <Link href={`${base}/${row.id}`}>Ver relatório</Link> },
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.importacoes.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created_at", desc: true }}
      itemLabel={["arquivo", "arquivos"]}
      emptyText="Nenhum arquivo enviado."
    />
  );
}
