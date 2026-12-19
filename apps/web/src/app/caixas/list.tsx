"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText } from "../vendas/labels";
import { differenceText } from "./labels";

export interface SessionRow {
  id: string;
  branch_name: string;
  terminal_name: string;
  opened_by_name: string;
  opened_at: string;
  closed_by_name: string | null;
  closed_at: string | null;
  status: "open" | "closed";
  opening_float: string;
  sale_count: number;
  sales_total: string;
  withdrawals: string;
  supplies: string;
  counted_total: string | null;
  difference_total: string | null;
  alert_count: number;
}

const positive = (value: string) => (Number(value) > 0 ? value : null);
const alertText = (row: SessionRow) => (row.alert_count === 0 ? "" : row.alert_count === 1 ? "1 alerta" : `${row.alert_count} alertas`);

const COLUMNS: DataTableColumn<SessionRow>[] = [
  {
    ...dateColumn<SessionRow>("opened_at", "Abertura", (row) => row.opened_at, dateTimeText),
    render: (row) => <Link href={`/caixas/${row.id}`}>{dateTimeText(row.opened_at)}</Link>,
  },
  textColumn("branch", "Filial", (row) => row.branch_name),
  textColumn("terminal", "Terminal", (row) => row.terminal_name),
  textColumn("operator", "Operador", (row) => row.opened_by_name),
  numberColumn("opening_float", "Fundo de troco", (row) => row.opening_float, brl),
  numberColumn("sale_count", "Vendas", (row) => row.sale_count),
  numberColumn("sales_total", "Total vendido", (row) => row.sales_total, brl),
  numberColumn("withdrawals", "Sangrias", (row) => positive(row.withdrawals), brl),
  numberColumn("supplies", "Suprimentos", (row) => positive(row.supplies), brl),
  {
    id: "closed_at",
    label: "Fechamento",
    text: (row) => (row.status === "open" ? "Aberto" : dateTimeText(row.closed_at ?? "")),
    sort: (row) => row.closed_at ?? "9999",
  },
  textColumn("closed_by", "Fechado por", (row) => row.closed_by_name, { hidden: true }),
  numberColumn("counted", "Contado", (row) => row.counted_total, brl, { hidden: true }),
  {
    id: "difference",
    label: "Diferença",
    text: (row) => (row.status === "open" ? "" : differenceText(row.difference_total)),
    sort: (row) => Number(row.difference_total ?? 0),
    render: (row) =>
      row.status === "open" ? null : <span className={Number(row.difference_total) === 0 ? styles.hint : styles.warning}>{differenceText(row.difference_total)}</span>,
  },
  {
    id: "alerts",
    label: "Alertas",
    text: alertText,
    sort: (row) => row.alert_count,
    render: (row) => (row.alert_count > 0 ? <span className={styles.warning}>{alertText(row)}</span> : null),
  },
];

/** Os caixas do período na tabela padrão; o caixa com alerta fica com a linha em outra cor. */
export function SessionTable({ rows, userId, resetKey }: { rows: SessionRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.caixas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "opened_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["caixa", "caixas"]}
      emptyText="Nenhum caixa com estes filtros."
      rowTone={(row) => (row.alert_count > 0 ? "warning" : undefined)}
    />
  );
}
