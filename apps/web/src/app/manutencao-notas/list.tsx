"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { cnpjText } from "../fornecedores/format";
import { dateText, dateTimeText, moneyText } from "../notas/format";

export interface PostedRow {
  id: string;
  branch_name: string;
  supplier_name: string;
  emitter_cnpj: string;
  series: number;
  number: string;
  issued_at: string;
  invoice_total: string;
  item_count: string;
  posted_at: string | null;
  has_return: boolean;
}

const COLUMNS: DataTableColumn<PostedRow>[] = [
  {
    id: "number",
    label: "Nota",
    sort: (r) => Number(r.number),
    text: (r) => `${r.number} / ${r.series}`,
    numeric: true,
    render: (r) => (
      <Link href={`/manutencao-notas/${r.id}`} onClick={(event) => event.stopPropagation()}>
        {r.number} / {r.series}
      </Link>
    ),
  },
  { id: "supplier", label: "Fornecedor", sort: (r) => r.supplier_name, text: (r) => r.supplier_name },
  { id: "emitter_cnpj", label: "CNPJ", sort: (r) => r.emitter_cnpj, text: (r) => cnpjText(r.emitter_cnpj) },
  { id: "branch", label: "Filial", sort: (r) => r.branch_name, text: (r) => r.branch_name },
  { id: "issued_at", label: "Emissão", sort: (r) => r.issued_at, text: (r) => dateText(r.issued_at) },
  { id: "posted_at", label: "Lançada em", sort: (r) => r.posted_at ?? "", text: (r) => (r.posted_at ? dateTimeText(r.posted_at) : "") },
  { id: "items", label: "Itens", sort: (r) => Number(r.item_count), text: (r) => r.item_count, numeric: true },
  { id: "total", label: "Total", sort: (r) => Number(r.invoice_total), text: (r) => moneyText(r.invoice_total), numeric: true },
  { id: "return", label: "Devolução", sort: (r) => (r.has_return ? 1 : 0), text: (r) => (r.has_return ? "Com devolução" : ""), hidden: true },
];

/** Notas lançadas; clicar abre a nota para consulta e manutenção. */
export function PostedInvoicesTable({ rows, resetKey, userId }: { rows: PostedRow[]; resetKey: string; userId: string }) {
  const router = useRouter();
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.manutencao-notas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "issued_at", desc: true }}
      resetKey={resetKey}
      onRowClick={(row) => router.push(`/manutencao-notas/${row.id}`)}
      emptyText="Nenhuma nota lançada com estes filtros."
      itemLabel={["nota", "notas"]}
    />
  );
}
