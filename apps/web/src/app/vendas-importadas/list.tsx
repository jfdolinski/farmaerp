"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText } from "../vendas/labels";
import { NOTE_PAYMENT_LABELS, noteText } from "./labels";

export interface ImportedSaleRow {
  id: string;
  branch_name: string;
  model: string;
  series: number;
  number: string;
  emitted_at: string;
  customer_id: string | null;
  customer_name: string | null;
  total: string;
  item_count: number;
  payment_methods: string[];
  canceled_at: string | null;
}

const note = (row: ImportedSaleRow) => noteText(row.model, row.series, row.number);

const COLUMNS: DataTableColumn<ImportedSaleRow>[] = [
  {
    id: "note",
    label: "Nota",
    text: (row) => `${note(row)}${row.canceled_at ? " Cancelada" : ""}`,
    sort: (row) => Number(row.number) || 0,
    render: (row) => (
      <>
        <Link href={`/vendas-importadas/${row.id}`}>{note(row)}</Link>
        {row.canceled_at && <small className={styles.warning}> Cancelada</small>}
      </>
    ),
  },
  dateColumn("emitted_at", "Emissão", (row) => row.emitted_at, dateTimeText),
  textColumn("branch", "Filial", (row) => row.branch_name),
  {
    ...textColumn<ImportedSaleRow>("customer", "Cliente", (row) => (row.customer_id ? row.customer_name : "Não identificado")),
    render: (row) => (row.customer_id ? <Link href={`/clientes/${row.customer_id}`}>{row.customer_name}</Link> : "Não identificado"),
  },
  textColumn("payment", "Pagamento", (row) => row.payment_methods.map((method) => NOTE_PAYMENT_LABELS[method] ?? method).join(", ")),
  numberColumn("items", "Itens", (row) => row.item_count),
  numberColumn("total", "Total", (row) => row.total, brl),
];

/** As vendas importadas do período na tabela padrão. */
export function ImportedSaleTable({ rows, userId, resetKey }: { rows: ImportedSaleRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.vendas-importadas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "emitted_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["venda", "vendas"]}
      emptyText="Nenhuma venda importada no período."
    />
  );
}
