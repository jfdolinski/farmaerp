"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { brl } from "../vendas/labels";

export interface AccountRow {
  account_id: string;
  customer_id: string;
  customer_code: string;
  customer_name: string;
  home_branch_name: string;
  credit_limit: string;
  status: "active" | "blocked";
  principal_open: string;
  charges_open: string;
  total_open: string;
  available: string;
  overdue_principal: string;
  oldest_due: string | null;
  overdue_days: number;
  blocked_by_overdue: boolean;
}

/** Data pura (AAAA-MM-DD) em dia/mês/ano, sem passar por fuso. */
const dayText = (iso: string) => iso.slice(0, 10).split("-").reverse().join("/");
const overdue = (row: AccountRow) => Number(row.overdue_principal) > 0;
const overdueText = (row: AccountRow) =>
  overdue(row) ? `${brl(row.overdue_principal)} · ${row.overdue_days} dias${row.oldest_due ? ` (desde ${dayText(row.oldest_due)})` : ""}` : "";
const statusText = (row: AccountRow) => (row.status === "blocked" ? "Bloqueado" : row.blocked_by_overdue ? "Bloqueado pelo atraso" : "Ativo");

const COLUMNS: DataTableColumn<AccountRow>[] = [
  {
    ...textColumn<AccountRow>("customer", "Cliente", (row) => `${row.customer_code} · ${row.customer_name}`),
    sort: (row) => row.customer_name,
    render: (row) => (
      <Link href={`/clientes/${row.customer_id}`}>
        {row.customer_code} · {row.customer_name}
      </Link>
    ),
  },
  textColumn("branch", "Filial", (row) => row.home_branch_name),
  numberColumn("limit", "Limite", (row) => row.credit_limit, brl),
  numberColumn("open", "Em aberto", (row) => row.principal_open, brl),
  numberColumn("charges", "Encargos", (row) => (Number(row.charges_open) > 0 ? row.charges_open : null), brl),
  numberColumn("available", "Disponível", (row) => row.available, brl),
  {
    id: "overdue",
    label: "Vencido",
    text: overdueText,
    sort: (row) => Number(row.overdue_principal),
    render: (row) => (overdue(row) ? <span className={styles.warning}>{overdueText(row)}</span> : null),
  },
  numberColumn("overdue_days", "Dias de atraso", (row) => (overdue(row) ? row.overdue_days : null), undefined, { hidden: true }),
  textColumn("status", "Situação", statusText),
];

/** As contas do crediário na tabela padrão; a conta com parcela vencida fica com a linha em outra cor. */
export function AccountTable({ rows, userId, resetKey }: { rows: AccountRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.crediario.${userId}`}
      rowKey={(row) => row.account_id}
      defaultSort={{ id: "customer", desc: false }}
      resetKey={resetKey}
      itemLabel={["conta", "contas"]}
      emptyText="Nenhuma conta nesta lista."
      rowTone={(row) => (overdue(row) ? "warning" : undefined)}
    />
  );
}
