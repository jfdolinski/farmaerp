"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { dateTimeText } from "../vendas/labels";
import { ResolveForm, RetryForm } from "./ui";

export interface ConflictRow {
  id: string;
  branch_name: string;
  terminal_name: string;
  kind: string;
  error_code: string;
  /** Motivo técnico do banco (qual conferência recusou), sem dado pessoal. */
  detail: string | null;
  payload: Record<string, unknown>;
  status: "open" | "resolved";
  created_at: string;
  resolved_at: string | null;
  resolved_by_name: string | null;
  resolution_note: string | null;
  can_resolve: boolean;
  last_retry_at: string | null;
  last_retry_by_name: string | null;
  last_retry_code: string | null;
}

/** O conflito com os textos do catálogo de erros já prontos (o catálogo é lido no servidor). */
export interface ConflictView extends ConflictRow {
  kind_text: string;
  reason_message: string;
  reason_action: string;
  retry_message: string | null;
}

const statusText = (row: ConflictView) =>
  row.status === "open" ? "Aberto" : `Resolvido em ${dateTimeText(row.resolved_at ?? row.created_at)} por ${row.resolved_by_name ?? ""}`;

const COLUMNS: DataTableColumn<ConflictView>[] = [
  dateColumn("created_at", "Quando", (row) => row.created_at, dateTimeText),
  textColumn("branch", "Filial", (row) => row.branch_name),
  textColumn("terminal", "Terminal", (row) => row.terminal_name),
  {
    ...textColumn<ConflictView>("kind", "O que chegou", (row) => row.kind_text),
    render: (row) => (
      <>
        {row.kind_text}
        <details>
          <summary>Ver conteúdo</summary>
          <pre className={styles.payload}>{JSON.stringify(row.payload, null, 2)}</pre>
        </details>
      </>
    ),
  },
  {
    ...textColumn<ConflictView>("reason", "Motivo", (row) => `${row.reason_message} ${row.error_code} ${row.detail ?? ""}`),
    render: (row) => (
      <>
        {row.reason_message}
        <small>
          {row.reason_action} · Código {row.error_code}
        </small>
        {row.detail && <small>Detalhe técnico: {row.detail}</small>}
        {row.status === "open" && row.last_retry_at && row.last_retry_code && (
          <small className={styles.warning}>
            Reaplicado em {dateTimeText(row.last_retry_at)} por {row.last_retry_by_name}, recusado de novo: {row.retry_message} (código{" "}
            {row.last_retry_code})
          </small>
        )}
      </>
    ),
  },
  textColumn("code", "Código do erro", (row) => row.error_code, { hidden: true }),
  {
    ...textColumn<ConflictView>("status", "Situação", (row) => [statusText(row), row.resolution_note].filter(Boolean).join(" ")),
    render: (row) =>
      row.status === "open" ? (
        row.can_resolve ? (
          <>
            <RetryForm id={row.id} />
            <ResolveForm id={row.id} />
          </>
        ) : (
          "Aberto"
        )
      ) : (
        <>
          {statusText(row)}
          <small>{row.resolution_note}</small>
        </>
      ),
  },
];

/** O que a central recusou dos terminais, na tabela padrão. */
export function ConflictTable({ rows, userId, resetKey }: { rows: ConflictView[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.sincronizacao.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["registro", "registros"]}
      emptyText="Nada recusado aqui."
    />
  );
}
