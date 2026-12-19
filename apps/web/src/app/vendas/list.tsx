"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText, FISCAL_LABELS, PAYMENT_LABELS, SITUATION_LABELS } from "./labels";

export interface SaleRow {
  id: string;
  code: string;
  branch_name: string;
  terminal_name: string;
  sold_at: string;
  operator_name: string;
  customer_name: string | null;
  total: string;
  item_count: number;
  payment_methods: string[];
  fiscal_status: string;
  alert_count: number;
  /** normal, partially_returned, returned ou canceled. */
  situation: string;
}

const situationText = (row: SaleRow) => (row.situation === "normal" ? "Normal" : (SITUATION_LABELS[row.situation] ?? row.situation));
const alertText = (row: SaleRow) => (row.alert_count === 0 ? "" : row.alert_count === 1 ? "1 alerta" : `${row.alert_count} alertas`);

const COLUMNS: DataTableColumn<SaleRow>[] = [
  { ...textColumn<SaleRow>("code", "Venda", (row) => row.code), render: (row) => <Link href={`/vendas/${row.id}`}>{row.code}</Link> },
  dateColumn("sold_at", "Quando", (row) => row.sold_at, dateTimeText),
  textColumn("branch", "Filial", (row) => row.branch_name),
  textColumn("terminal", "Terminal", (row) => row.terminal_name),
  textColumn("operator", "Operador", (row) => row.operator_name),
  textColumn("customer", "Cliente", (row) => row.customer_name ?? "Não identificado"),
  textColumn("payment", "Pagamento", (row) => row.payment_methods.map((method) => PAYMENT_LABELS[method] ?? method).join(", ")),
  numberColumn("items", "Itens", (row) => row.item_count, undefined, { hidden: true }),
  numberColumn("total", "Total", (row) => row.total, brl),
  {
    ...textColumn<SaleRow>("situation", "Situação", situationText),
    render: (row) => (row.situation === "normal" ? "Normal" : <span className={styles.warning}>{situationText(row)}</span>),
  },
  textColumn("fiscal", "Nota fiscal", (row) => FISCAL_LABELS[row.fiscal_status] ?? row.fiscal_status),
  {
    id: "alerts",
    label: "Alertas",
    text: alertText,
    sort: (row) => row.alert_count,
    render: (row) => (row.alert_count > 0 ? <span className={styles.warning}>{alertText(row)}</span> : null),
  },
];

/** As vendas do período na tabela padrão; a venda com alerta fica com a linha em outra cor. */
export function SaleTable({ rows, userId, resetKey }: { rows: SaleRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.vendas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "sold_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["venda", "vendas"]}
      emptyText="Nenhuma venda com estes filtros."
      rowTone={(row) => (row.alert_count > 0 ? "warning" : undefined)}
    />
  );
}
