"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../../shell/data-table-columns";
import styles from "../../terminais/page.module.css";
import { actionText, secondsText, type SlowClient, type SlowRoute, TIMEOUT_MS } from "./labels";

const when = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

/** Uma linha por rota da API; as que mais custaram no período vêm primeiro. */
export function RouteTable({ rows, userId, oneClient, resetKey }: { rows: SlowRoute[]; userId: string; oneClient: boolean; resetKey: string }) {
  const columns: DataTableColumn<SlowRoute>[] = [
    textColumn("route", "Rota", (row) => row.route),
    textColumn("action", "Tipo", (row) => actionText(row.method)),
    numberColumn("requests", "Vezes lenta", (row) => row.requests),
    { ...numberColumn<SlowRoute>("average", "Tempo médio", (row) => row.average_ms), render: (row) => secondsText(row.average_ms) },
    {
      ...numberColumn<SlowRoute>("max", "Pior tempo", (row) => row.max_ms),
      render: (row) => <span className={row.max_ms >= TIMEOUT_MS ? styles.warning : undefined}>{secondsText(row.max_ms)}</span>,
    },
    { ...numberColumn<SlowRoute>("total", "Tempo somado", (row) => row.total_ms), render: (row) => secondsText(row.total_ms) },
    ...(oneClient ? [] : [numberColumn<SlowRoute>("clients", "Clientes", (row) => row.clients)]),
    numberColumn("days", "Dias", (row) => row.days),
    dateColumn("last", "Última vez", (row) => row.last_at, when),
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.lentidao.rotas.${oneClient ? "cliente." : ""}${userId}`}
      rowKey={(row) => `${row.method} ${row.route}`}
      defaultSort={{ id: "total", desc: true }}
      resetKey={resetKey}
      itemLabel={["rota", "rotas"]}
      emptyText="Nenhuma requisição lenta no período."
    />
  );
}

/** Uma linha por cliente que teve requisição lenta no período. */
export function ClientTable({ rows, userId, routesHref, resetKey }: { rows: SlowClient[]; userId: string; routesHref: string; resetKey: string }) {
  const columns: DataTableColumn<SlowClient>[] = [
    {
      ...textColumn<SlowClient>("name", "Cliente", (row) => row.name),
      render: (row) => <Link href={`${routesHref}&cliente=${row.group_id}`}>{row.name}</Link>,
    },
    numberColumn("requests", "Vezes lenta", (row) => row.requests),
    numberColumn("routes", "Rotas", (row) => row.routes),
    {
      ...numberColumn<SlowClient>("max", "Pior tempo", (row) => row.max_ms),
      render: (row) => <span className={row.max_ms >= TIMEOUT_MS ? styles.warning : undefined}>{secondsText(row.max_ms)}</span>,
    },
    dateColumn("last", "Última vez", (row) => row.last_at, when),
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.lentidao.clientes.${userId}`}
      rowKey={(row) => row.group_id}
      defaultSort={{ id: "requests", desc: true }}
      resetKey={resetKey}
      itemLabel={["cliente", "clientes"]}
      emptyText="Nenhum cliente com requisição lenta no período."
    />
  );
}
