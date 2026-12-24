"use client";

import { useActionState, useMemo } from "react";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { textColumn } from "../shell/data-table-columns";
import { ErrorNotice } from "../error-notice";
import { type ActionState, removePrintServer } from "./actions";
import styles from "./page.module.css";

/** Computador com o Suri Impressão, como o banco manda (v_print_server). */
export interface PrintServerRow {
  id: string;
  branch_id: string;
  branch_name: string;
  name: string;
  app_version: string;
  printers: string[];
  last_seen_at: string | null;
  connectivity: "online" | "offline";
}

const seenText = (value: string | null) =>
  value ? new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" }) : "Nunca";
const statusText = (row: PrintServerRow) => (row.connectivity === "online" ? "Online" : "Offline");

function RemoveForm({ id }: { id: string }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(removePrintServer, {});
  return (
    <details className={styles.reason}>
      <summary>Remover</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <p className={styles.hint}>Para o computador que saiu de uso. Se um caixa ainda imprimir por ele, volta para a lista sozinho.</p>
        <button type="submit" disabled={pending} className={styles.danger}>
          Remover da lista
        </button>
        <ErrorNotice error={state.error} />
      </form>
    </details>
  );
}

/** Os computadores com o Suri Impressão: online é ter dado sinal nos últimos 3 minutos. */
export function PrintServerTable({ rows, userId, canRemove }: { rows: PrintServerRow[]; userId: string; canRemove: boolean }) {
  const columns = useMemo<DataTableColumn<PrintServerRow>[]>(
    () => [
      textColumn("branch", "Filial", (row) => row.branch_name),
      textColumn("name", "Computador", (row) => row.name),
      {
        ...textColumn<PrintServerRow>("connectivity", "Conexão", statusText),
        render: (row) => (
          <>
            <span className={`${styles.badge} ${styles[row.connectivity]}`}>{statusText(row)}</span>
            <small>Visto: {seenText(row.last_seen_at)}</small>
          </>
        ),
      },
      textColumn("version", "Versão", (row) => row.app_version),
      textColumn("printers", "Impressoras compartilhadas", (row) => row.printers.join(", ") || "Nenhuma"),
      ...(canRemove
        ? [{ id: "actions", label: "Ações", text: () => "", sort: () => 0, render: (row: PrintServerRow) => <RemoveForm id={row.id} /> }]
        : []),
    ],
    [canRemove],
  );
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.suri-impressao.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "branch", desc: false }}
      itemLabel={["computador", "computadores"]}
      emptyText="Nenhum computador com o Suri Impressão."
    />
  );
}
