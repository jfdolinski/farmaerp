"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText } from "../vendas/labels";
import cash from "./caixas.module.css";
import { differenceText, methodsInside, SITUATION_TEXT, situationOf, sumTotals, type Totals } from "./labels";

export interface SessionRow {
  id: string;
  branch_name: string;
  terminal_name: string;
  opened_by_name: string;
  opened_at: string;
  closed_by_name: string | null;
  closed_at: string | null;
  status: "open" | "closed";
  reviewed_at: string | null;
  reviewed_by_name: string | null;
  opening_float: string;
  sale_count: number;
  sales_total: string;
  withdrawals: string;
  supplies: string;
  counted_total: string | null;
  difference_total: string | null;
  alert_count: number;
  totals: Totals;
  outside_methods: string[];
}

const positive = (value: string) => (Number(value) > 0 ? value : null);
const alertText = (row: SessionRow) => (row.alert_count === 0 ? "" : row.alert_count === 1 ? "1 alerta" : `${row.alert_count} alertas`);

const columnsFor = (href: (id: string) => string, rows: SessionRow[]): DataTableColumn<SessionRow>[] => [
  {
    ...dateColumn<SessionRow>("opened_at", "Abertura", (row) => row.opened_at, dateTimeText),
    render: (row) => (
      <Link href={href(row.id)} onClick={(event) => event.stopPropagation()}>
        {dateTimeText(row.opened_at)}
      </Link>
    ),
  },
  textColumn("branch", "Filial", (row) => row.branch_name),
  textColumn("terminal", "Terminal", (row) => row.terminal_name),
  textColumn("operator", "Operador", (row) => row.opened_by_name),
  textColumn("situation", "Situação", (row) => SITUATION_TEXT[situationOf(row)]),
  { ...numberColumn<SessionRow>("total", "Total", (row) => sumTotals(row.totals), brl), render: (row) => <strong>{brl(sumTotals(row.totals))}</strong> },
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
  ...methodsInside(rows).map((method) => numberColumn<SessionRow>(method.id, method.label, (row) => row.totals[method.id], brl)),
  numberColumn("sale_count", "Vendas", (row) => row.sale_count, undefined, { hidden: true }),
  numberColumn("sales_total", "Total vendido (todas as formas)", (row) => row.sales_total, brl, { hidden: true }),
  numberColumn("opening_float", "Fundo de troco", (row) => row.opening_float, brl, { hidden: true }),
  numberColumn("withdrawals", "Sangrias", (row) => positive(row.withdrawals), brl, { hidden: true }),
  numberColumn("supplies", "Suprimentos", (row) => positive(row.supplies), brl, { hidden: true }),
  numberColumn("counted", "Informado", (row) => row.counted_total, brl, { hidden: true }),
  dateColumn("closed_at", "Fechamento", (row) => row.closed_at, dateTimeText, { hidden: true }),
  textColumn("closed_by", "Fechado por", (row) => row.closed_by_name, { hidden: true }),
  textColumn("reviewed_by", "Conferido por", (row) => row.reviewed_by_name, { hidden: true }),
];

/** Os caixas do filtro; clicar na linha abre os detalhes na terceira aba. [query] é o filtro, para voltar igual. */
export function SessionTable({ rows, userId, query, selected }: { rows: SessionRow[]; userId: string; query: string; selected?: string }) {
  const router = useRouter();
  const href = (id: string) => `/caixas?${query}&caixa=${id}&aba=detalhes`;
  return (
    <div className={cash.panel}>
      <DataTable
        rows={rows}
        columns={columnsFor(href, rows)}
        storageKey={`suri.tabela.fechamento-caixa.${userId}`}
        rowKey={(row) => row.id}
        defaultSort={{ id: "opened_at", desc: true }}
        resetKey={query}
        itemLabel={["caixa", "caixas"]}
        emptyText="Nenhum caixa com estes filtros."
        rowTone={(row) => (row.alert_count > 0 ? "warning" : undefined)}
        activeRow={selected}
        onRowClick={(row) => router.push(href(row.id))}
      />
    </div>
  );
}
