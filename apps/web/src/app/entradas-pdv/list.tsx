"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { dateTimeText } from "../vendas/labels";
import { AUTH_ALERT_LABELS, AUTH_EVENT_LABELS, AUTH_METHOD_LABELS, AUTH_PURPOSE_LABELS } from "./labels";

export interface AuthEventRow {
  id: string;
  occurred_at: string;
  branch_name: string;
  terminal_name: string;
  user_id: string;
  user_code: number;
  user_name: string;
  event: string;
  purpose: string;
  method: string;
  authorized_by_name: string | null;
  alert: string | null;
}

const alertText = (row: AuthEventRow) => (row.alert ? (AUTH_ALERT_LABELS[row.alert] ?? row.alert) : "");
const eventText = (row: AuthEventRow) => AUTH_EVENT_LABELS[row.event] ?? row.event;

const COLUMNS: DataTableColumn<AuthEventRow>[] = [
  dateColumn("occurred_at", "Quando", (row) => row.occurred_at, dateTimeText),
  textColumn("branch", "Filial", (row) => row.branch_name),
  textColumn("terminal", "Terminal", (row) => row.terminal_name),
  {
    ...textColumn<AuthEventRow>("user", "Pessoa", (row) => `${row.user_name} ${row.user_code}`),
    sort: (row) => row.user_name,
    render: (row) => (
      <>
        {row.user_name}
        <small>Código {row.user_code}</small>
      </>
    ),
  },
  textColumn("purpose", "Para", (row) => AUTH_PURPOSE_LABELS[row.purpose] ?? row.purpose),
  {
    ...textColumn<AuthEventRow>("method", "Forma", (row) =>
      [AUTH_METHOD_LABELS[row.method] ?? row.method, row.authorized_by_name && `Liberada por ${row.authorized_by_name}`].filter(Boolean).join(" "),
    ),
    render: (row) => (
      <>
        {AUTH_METHOD_LABELS[row.method] ?? row.method}
        {row.authorized_by_name && <small>Liberada por {row.authorized_by_name}</small>}
      </>
    ),
  },
  {
    ...textColumn<AuthEventRow>("result", "Resultado", (row) => [eventText(row), alertText(row)].filter(Boolean).join(" ")),
    render: (row) => (
      <>
        <span className={row.event === "success" ? undefined : styles.warning}>{eventText(row)}</span>
        {row.alert && <small className={styles.warning}>{alertText(row)}</small>}
      </>
    ),
  },
];

/** As entradas no PDV na tabela padrão; a entrada marcada (alerta) fica com a linha em outra cor. */
export function AuthEventTable({ rows, userId, resetKey }: { rows: AuthEventRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.entradas-pdv.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "occurred_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["entrada", "entradas"]}
      emptyText="Nenhuma entrada neste período."
      rowTone={(row) => (row.alert ? "warning" : undefined)}
    />
  );
}
