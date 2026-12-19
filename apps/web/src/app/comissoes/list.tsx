"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { numberColumn, textColumn } from "../shell/data-table-columns";
import { money } from "./shared";

export interface SellerRow {
  seller_id: string;
  code: number | null;
  name: string;
  sold: number;
  returned: number;
  commission: number;
  sales: number;
}

/** Os vendedores do período na tabela padrão; `detail` são os filtros que seguem para o detalhe. */
export function SellerTable({ rows, detail, userId }: { rows: SellerRow[]; detail: string; userId: string }) {
  const columns: DataTableColumn<SellerRow>[] = [
    numberColumn("code", "Código", (row) => row.code, (value) => String(value)),
    { ...textColumn<SellerRow>("name", "Vendedor", (row) => row.name), render: (row) => <Link href={`/comissoes/${row.seller_id}?${detail}`}>{row.name}</Link> },
    numberColumn("sales", "Vendas", (row) => row.sales),
    numberColumn("sold", "Vendido", (row) => row.sold, money),
    numberColumn("returned", "Devolvido ou cancelado", (row) => row.returned, money),
    { ...numberColumn<SellerRow>("commission", "Comissão", (row) => row.commission, money), render: (row) => <strong>{money(row.commission)}</strong> },
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.comissoes.${userId}`}
      rowKey={(row) => row.seller_id}
      defaultSort={{ id: "commission", desc: true }}
      resetKey={detail}
      itemLabel={["vendedor", "vendedores"]}
      emptyText="Nenhuma comissão no período."
    />
  );
}
