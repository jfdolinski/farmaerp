"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { cnpjText } from "../fornecedores/format";
import { ARRIVAL_LABELS, dateText, dateTimeText, moneyText } from "../notas/format";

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
  access_key: string;
  protocol_number: string;
  authorized_at: string;
  purpose: number;
  emitter_name: string;
  products_total: string;
  discount_total: string;
  freight_total: string;
  insurance_total: string;
  other_total: string;
  ipi_total: string;
  st_total: string;
  source: string;
}

/** finNFe da nota. */
const PURPOSE_LABELS: Record<number, string> = { 1: "Normal", 2: "Complementar", 3: "Ajuste", 4: "Devolução" };
const purposeText = (row: PostedRow) => PURPOSE_LABELS[row.purpose] ?? "";
const sourceText = (row: PostedRow) => {
  const text = ARRIVAL_LABELS[row.source] ?? "";
  return text.charAt(0).toUpperCase() + text.slice(1);
};
/** Coluna de valor da nota. */
const money = (id: string, label: string, value: (row: PostedRow) => string): DataTableColumn<PostedRow> => ({
  id,
  label,
  sort: (row) => Number(value(row)),
  text: (row) => moneyText(value(row)),
  numeric: true,
});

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
  { id: "emitter_name", label: "Razão social na nota", sort: (r) => r.emitter_name, text: (r) => r.emitter_name },
  { id: "emitter_cnpj", label: "CNPJ", sort: (r) => r.emitter_cnpj, text: (r) => cnpjText(r.emitter_cnpj) },
  { id: "branch", label: "Filial", sort: (r) => r.branch_name, text: (r) => r.branch_name },
  { id: "issued_at", label: "Emissão", sort: (r) => r.issued_at, text: (r) => dateText(r.issued_at) },
  { id: "posted_at", label: "Lançada em", sort: (r) => r.posted_at ?? "", text: (r) => (r.posted_at ? dateTimeText(r.posted_at) : "") },
  { id: "purpose", label: "Finalidade", sort: purposeText, text: purposeText },
  { id: "source", label: "Origem", sort: sourceText, text: sourceText },
  { id: "access_key", label: "Chave de acesso", sort: (r) => r.access_key, text: (r) => r.access_key },
  { id: "protocol_number", label: "Protocolo", sort: (r) => r.protocol_number, text: (r) => r.protocol_number },
  { id: "authorized_at", label: "Autorizada em", sort: (r) => r.authorized_at, text: (r) => dateTimeText(r.authorized_at) },
  { id: "items", label: "Itens", sort: (r) => Number(r.item_count), text: (r) => r.item_count, numeric: true },
  money("products_total", "Produtos", (r) => r.products_total),
  money("discount_total", "Desconto", (r) => r.discount_total),
  money("freight_total", "Frete", (r) => r.freight_total),
  money("insurance_total", "Seguro", (r) => r.insurance_total),
  money("other_total", "Outras despesas", (r) => r.other_total),
  money("ipi_total", "IPI", (r) => r.ipi_total),
  money("st_total", "ST", (r) => r.st_total),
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
