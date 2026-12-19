"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";

export interface PresentRow {
  userId: string;
  name: string;
  first: string;
  last: string;
  count: number;
}

const hour = (iso: string) => new Date(iso).toLocaleTimeString("pt-BR", { timeZone: "America/Sao_Paulo", hour: "2-digit", minute: "2-digit" });

const COLUMNS: DataTableColumn<PresentRow>[] = [
  textColumn("name", "Pessoa", (row) => row.name),
  dateColumn("first", "Primeira presença", (row) => row.first, hour),
  dateColumn("last", "Última presença", (row) => (row.count > 1 ? row.last : null), hour),
  numberColumn("count", "Registros", (row) => row.count),
];

/** Quem compareceu no dia, na tabela padrão. */
export function PresentTable({ rows, userId, resetKey }: { rows: PresentRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.comparecimento.${userId}`}
      rowKey={(row) => row.userId}
      defaultSort={{ id: "name", desc: false }}
      resetKey={resetKey}
      itemLabel={["pessoa", "pessoas"]}
      emptyText="Ninguém registrou presença."
    />
  );
}
