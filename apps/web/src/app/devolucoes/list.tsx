"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText } from "../vendas/labels";
import { DESTINATION_LABELS, payoutText } from "./labels";

export interface ReturnRow {
  id: string;
  code: string;
  branch_name: string;
  terminal_name: string;
  returned_at: string;
  sale_id: string;
  sale_code: string;
  operator_name: string;
  authorized_by_name: string | null;
  customer_name: string | null;
  credit_used: string | null;
  agreement_name: string | null;
  reason: string;
  destination: string;
  total: string;
  paid: boolean;
  item_count: number;
  alert: boolean;
}

const destinationText = (row: ReturnRow) => `${DESTINATION_LABELS[row.destination] ?? row.destination}${row.agreement_name ? ` · ${row.agreement_name}` : ""}`;
const payout = (row: ReturnRow) => payoutText(row.destination, row.paid, Number(row.total), row.credit_used === null ? null : Number(row.credit_used));
const unpaid = (row: ReturnRow) => row.destination === "cash" && !row.paid;

const COLUMNS: DataTableColumn<ReturnRow>[] = [
  { ...textColumn<ReturnRow>("code", "Devolução", (row) => row.code), render: (row) => <Link href={`/devolucoes/${row.id}`}>{row.code}</Link> },
  dateColumn("returned_at", "Quando", (row) => row.returned_at, dateTimeText),
  { ...textColumn<ReturnRow>("sale", "Venda", (row) => row.sale_code), render: (row) => <Link href={`/vendas/${row.sale_id}`}>{row.sale_code}</Link> },
  textColumn("branch", "Filial", (row) => row.branch_name),
  textColumn("terminal", "Terminal", (row) => row.terminal_name),
  textColumn("operator", "Quem fez", (row) => row.operator_name),
  {
    id: "authorized",
    label: "Liberada por",
    text: (row) => (row.alert ? "Sem a permissão" : (row.authorized_by_name ?? "")),
    sort: (row) => (row.alert ? "" : (row.authorized_by_name ?? "~")),
    render: (row) => (row.alert ? <span className={styles.warning}>Sem a permissão</span> : row.authorized_by_name),
  },
  textColumn("customer", "Cliente", (row) => row.customer_name),
  textColumn("reason", "Motivo", (row) => row.reason),
  textColumn("destination", "Destino", destinationText),
  { ...textColumn<ReturnRow>("payout", "Pagamento", payout), render: (row) => <span className={unpaid(row) ? styles.warning : undefined}>{payout(row)}</span> },
  numberColumn("items", "Itens", (row) => row.item_count),
  numberColumn("total", "Valor", (row) => row.total, brl),
];

/** As devoluções do período na tabela padrão; a feita sem a permissão fica com a linha em outra cor. */
export function ReturnTable({ rows, userId, resetKey }: { rows: ReturnRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.devolucoes.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "returned_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["devolução", "devoluções"]}
      emptyText="Nenhuma devolução com estes filtros."
      rowTone={(row) => (row.alert ? "warning" : undefined)}
    />
  );
}
