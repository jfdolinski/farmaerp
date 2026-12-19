"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../../shell/data-table-columns";

export interface AbcCustomer {
  customer_id: string;
  code: number;
  name: string;
  curve: string;
  sales_count: number;
  calculated_at: string;
}

const when = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

const COLUMNS: DataTableColumn<AbcCustomer>[] = [
  numberColumn("code", "Código", (row) => row.code, (code) => String(code), { numeric: false }),
  { ...textColumn<AbcCustomer>("name", "Cliente", (row) => row.name), render: (row) => <Link href={`/clientes/${row.customer_id}`}>{row.name}</Link> },
  numberColumn("sales", "Vendas no período", (row) => row.sales_count),
  dateColumn("calculated_at", "Calculado em", (row) => row.calculated_at, when),
];

/** Os clientes de uma curva na tabela padrão. */
export function AbcTable({ rows, userId, resetKey }: { rows: AbcCustomer[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.curva-abc.${userId}`}
      rowKey={(row) => row.customer_id}
      defaultSort={{ id: "sales", desc: true }}
      resetKey={resetKey}
      itemLabel={["cliente", "clientes"]}
      emptyText="Nenhum cliente nesta curva."
    />
  );
}
