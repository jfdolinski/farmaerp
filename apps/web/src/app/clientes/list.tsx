"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { textColumn } from "../shell/data-table-columns";

export interface CustomerRow {
  id: string;
  code: string;
  person_type: string;
  name: string;
  trade_name: string | null;
  document_masked: string;
  city: string | null;
  state: string | null;
}

const COLUMNS: DataTableColumn<CustomerRow>[] = [
  { ...textColumn<CustomerRow>("code", "Código", (row) => String(row.code)), sort: (row) => Number(row.code) || 0 },
  {
    ...textColumn<CustomerRow>("name", "Nome", (row) => [row.name, row.trade_name].filter(Boolean).join(" ")),
    sort: (row) => row.name,
    render: (row) => (
      <>
        <Link href={`/clientes/${row.id}`}>{row.name}</Link>
        {row.trade_name && <small>{row.trade_name}</small>}
      </>
    ),
  },
  textColumn("document", "Documento", (row) => row.document_masked),
  textColumn("city", "Cidade", (row) => [row.city, row.state].filter(Boolean).join(" - ")),
  textColumn("person_type", "Pessoa", (row) => (row.person_type === "company" ? "Jurídica" : "Física"), { hidden: true }),
];

/** Os clientes da busca na tabela padrão. */
export function CustomerTable({ rows, userId, resetKey }: { rows: CustomerRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.clientes.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "name", desc: false }}
      resetKey={resetKey}
      itemLabel={["cliente", "clientes"]}
      emptyText="Nenhum cliente encontrado."
    />
  );
}
