"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { documentText } from "./format";

export interface SupplierListRow {
  id: string;
  cnpj: string;
  legal_name: string;
  trade_name: string | null;
  city: string | null;
  state: string | null;
  product_count: string;
}

const COLUMNS: DataTableColumn<SupplierListRow>[] = [
  {
    id: "legal_name",
    label: "Fornecedor",
    text: (row) => row.legal_name,
    sort: (row) => row.legal_name,
    render: (row) => <Link href={`/fornecedores/${row.id}`}>{row.legal_name}</Link>,
  },
  { id: "trade_name", label: "Nome fantasia", text: (row) => row.trade_name ?? "", sort: (row) => row.trade_name ?? "" },
  { id: "cnpj", label: "CPF ou CNPJ", text: (row) => documentText(row.cnpj), sort: (row) => row.cnpj },
  { id: "city", label: "Cidade", text: (row) => row.city ?? "", sort: (row) => row.city ?? "" },
  { id: "state", label: "UF", text: (row) => row.state ?? "", sort: (row) => row.state ?? "" },
  { id: "products", label: "Códigos", numeric: true, text: (row) => Number(row.product_count).toLocaleString("pt-BR"), sort: (row) => Number(row.product_count) },
];

/** Os fornecedores na tabela padrão. */
export function SupplierTable({ rows, userId, resetKey }: { rows: SupplierListRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.fornecedores.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "legal_name", desc: false }}
      resetKey={resetKey}
      itemLabel={["fornecedor", "fornecedores"]}
      emptyText="Nenhum fornecedor encontrado."
    />
  );
}
