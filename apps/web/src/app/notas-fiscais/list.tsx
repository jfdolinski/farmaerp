"use client";

import Link from "next/link";
import { useMemo, useState } from "react";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import { limitSelection } from "../shell/selection-limit";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText } from "../vendas/labels";
import { CENTRAL_LIMIT } from "./resend-batch";
import { useResendBatch } from "./resend-panel";
import { CancelForm, DismissButton, DocumentActions } from "./ui";

export interface FiscalRow {
  id: string;
  sale_id: string;
  sale_code: string;
  branch_name: string;
  terminal_name: string;
  model: string;
  series: number;
  number: string;
  access_key: string;
  environment: number;
  emission_type: number;
  status: string;
  status_code: string | null;
  reason: string | null;
  emitted_at: string;
  authorized_at: string | null;
  total: string;
  resend_attempted_at: string | null;
  resend_status: string | null;
  resend_message: string | null;
  alert: boolean;
  cancel_note: string | null;
  cancelable_until: string | null;
  /** A situação permite reenviar à Sefaz e a pessoa tem a permissão na filial da nota. */
  can_resend: boolean;
}

export const STATUS_LABELS: Record<string, string> = {
  authorized: "Autorizada",
  contingency: "Em contingência",
  pending: "Pendente",
  rejected: "Rejeitada",
  canceled: "Cancelada",
};

const noteName = (row: FiscalRow) => `${row.model === "55" ? "NF-e" : "NFC-e"} ${row.series}/${row.number}`;
const resendText = (row: FiscalRow) =>
  row.resend_status
    ? `Reenvio pela central: ${row.resend_status === "authorized" ? "autorizada" : row.resend_status === "refused" ? "recusada" : "sem Sefaz"}${row.resend_message ? ` · ${row.resend_message}` : ""}`
    : "";
const rejection = (row: FiscalRow) => (row.status_code && row.status !== "authorized" ? `${row.status_code} ${row.reason ?? ""}` : "");
const statusText = (row: FiscalRow) =>
  [STATUS_LABELS[row.status] ?? row.status, rejection(row), resendText(row), row.cancel_note].filter(Boolean).join(" ");

/** As notas fiscais na tabela padrão; a nota com alerta fica com a linha em outra cor. */
export function FiscalNoteTable({
  rows,
  userId,
  resetKey,
  canCancel,
}: {
  rows: FiscalRow[];
  userId: string;
  resetKey: string;
  canCancel: boolean;
}) {
  const { running, start } = useResendBatch();
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [cut, setCut] = useState(0);
  // A seleção vale para as linhas que estão na tela e ainda podem ser reenviadas.
  const marked = rows.filter((row) => row.can_resend && selected.has(row.id));
  const selectable = rows.some((row) => row.can_resend);
  const mark = (next: Set<string>) => {
    const limited = limitSelection(next, CENTRAL_LIMIT);
    setSelected(limited.selected);
    setCut(limited.cut);
  };
  const columns = useMemo<DataTableColumn<FiscalRow>[]>(
    () => [
      {
        ...textColumn<FiscalRow>("note", "Nota", (row) => `${noteName(row)} ${row.access_key}`),
        sort: (row) => Number(row.number) || 0,
        render: (row) => (
          <>
            {noteName(row)}
            {row.environment === 2 && <small className={styles.hint}> · homologação</small>}
            {row.model !== "55" && row.series === 999 && <small className={styles.hint}> · simulada (sem Sefaz)</small>}
            <br />
            <small className={styles.hint}>{row.access_key}</small>
          </>
        ),
      },
      {
        ...textColumn<FiscalRow>("sale", "Venda", (row) => row.sale_code),
        render: (row) => (row.status === "canceled" ? row.sale_code : <Link href={`/vendas/${row.sale_id}`}>{row.sale_code}</Link>),
      },
      textColumn("branch", "Filial", (row) => row.branch_name),
      textColumn("terminal", "Terminal", (row) => row.terminal_name),
      dateColumn("emitted_at", "Emissão", (row) => row.emitted_at, dateTimeText),
      dateColumn("authorized_at", "Autorização", (row) => row.authorized_at, dateTimeText, { hidden: true }),
      {
        ...textColumn<FiscalRow>("status", "Situação", statusText),
        sort: (row) => STATUS_LABELS[row.status] ?? row.status,
        render: (row) => (
          <>
            {STATUS_LABELS[row.status] ?? row.status}
            {row.emission_type === 9 && row.status !== "authorized" && <small className={styles.hint}> (emitida sem internet)</small>}
            {rejection(row) && (
              <small className={styles.hint}>
                <br />
                {rejection(row)}
              </small>
            )}
            {row.resend_status && (
              <small className={row.resend_status === "refused" ? styles.warning : styles.hint}>
                <br />
                {resendText(row)}
              </small>
            )}
            {row.cancel_note && (
              <small className={styles.warning}>
                <br />
                {row.cancel_note}
              </small>
            )}
          </>
        ),
      },
      numberColumn("total", "Total", (row) => row.total, brl),
      {
        id: "actions",
        label: "Ações",
        text: () => "",
        sort: () => 0,
        render: (row) => (
          <details>
            <summary>Ações</summary>
            <div className={styles.stack}>
              <DocumentActions id={row.id} canResend={row.can_resend} />
              {canCancel && row.status === "authorized" && row.cancelable_until && (
                <CancelForm id={row.id} until={row.cancelable_until} model={row.model} />
              )}
              <p>
                <a href={`/notas-fiscais/${row.id}/xml`}>Baixar o XML</a>
                {row.model === "55" && row.status === "authorized" && (
                  <>
                    {" "}
                    · <a href={`/notas-fiscais/${row.id}/danfe`}>DANFE (A4)</a>
                  </>
                )}
                {row.model === "55" && ["authorized", "canceled"].includes(row.status) && (
                  <>
                    {" "}
                    · <a href={`/nfe-correcao/sale/${row.id}?voltar=/notas-fiscais`}>Carta de correção</a>
                  </>
                )}
                {row.status === "canceled" && (
                  <>
                    {" "}
                    · <a href={`/notas-fiscais/${row.id}/xml?kind=cancel`}>XML do cancelamento</a>
                  </>
                )}
              </p>
              {row.alert && <DismissButton id={row.id} />}
            </div>
          </details>
        ),
      },
    ],
    [canCancel],
  );
  return (
    <>
      {cut > 0 && (
        <p className={styles.warning}>
          Vão até {CENTRAL_LIMIT} notas por vez: só as {CENTRAL_LIMIT} primeiras ficaram marcadas.
        </p>
      )}
      <DataTable
        rows={rows}
        columns={columns}
        storageKey={`suri.tabela.notas-fiscais.${userId}`}
        rowKey={(row) => row.id}
        defaultSort={{ id: "emitted_at", desc: true }}
        resetKey={resetKey}
        itemLabel={["nota", "notas"]}
        emptyText="Nenhuma nota com estes filtros."
        rowTone={(row) => (row.alert ? "warning" : undefined)}
        selection={
          selectable
            ? { selected: new Set(marked.map((row) => row.id)), onChange: mark, canSelect: (row) => row.can_resend && !running, label: noteName }
            : undefined
        }
        actions={
          selectable ? (
            <>
              {marked.length > 0 && (
                <button type="button" disabled={running} onClick={() => mark(new Set())}>
                  Desmarcar
                </button>
              )}
              <button
                type="button"
                disabled={running || marked.length === 0}
                onClick={() => {
                  const notes = marked.map((row) => ({ id: row.id, name: `${noteName(row)} (${row.branch_name})` }));
                  if (start(notes, marked.filter((row) => row.status === "rejected").length)) mark(new Set());
                }}
              >
                {running ? "Reenviando..." : `Reenviar à Sefaz (${marked.length})`}
              </button>
            </>
          ) : undefined
        }
      />
    </>
  );
}

export interface VoidRow {
  id: string;
  branch_name: string;
  series: number;
  first_number: string;
  last_number: string;
  reason: string;
  protocol: string;
  voided_at: string;
  requested_by_name: string | null;
}

const VOID_COLUMNS: DataTableColumn<VoidRow>[] = [
  textColumn("branch", "Filial", (row) => row.branch_name),
  numberColumn("series", "Série", (row) => row.series, (series) => String(series), { numeric: false }),
  {
    ...textColumn<VoidRow>("numbers", "Números", (row) => (row.last_number !== row.first_number ? `${row.first_number} a ${row.last_number}` : row.first_number)),
    sort: (row) => Number(row.first_number) || 0,
  },
  textColumn("reason", "Motivo", (row) => row.reason),
  textColumn("protocol", "Protocolo", (row) => row.protocol),
  dateColumn("voided_at", "Quando", (row) => row.voided_at, dateTimeText),
  textColumn("requested_by", "Quem pediu", (row) => row.requested_by_name),
];

/** As faixas de numeração inutilizadas na tabela padrão. */
export function VoidTable({ rows, userId }: { rows: VoidRow[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={VOID_COLUMNS}
      storageKey={`suri.tabela.inutilizacoes.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "voided_at", desc: true }}
      itemLabel={["faixa", "faixas"]}
      emptyText="Nenhuma faixa inutilizada."
    />
  );
}
