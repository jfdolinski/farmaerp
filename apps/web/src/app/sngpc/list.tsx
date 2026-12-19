"use client";

import { useMemo } from "react";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { dayText, KIND, LOSS_REASON, prescriptionText, quantityText, type SngpcMovement } from "./format";
import { ReopenButton } from "./ui";

export interface SubmissionRow {
  id: string;
  kind: "inventory" | "movements";
  status: "built" | "sent" | "accepted" | "rejected";
  period_start: string;
  period_end: string;
  movement_count: number;
  protocol: string | null;
  sent_at: string | null;
  result_at: string | null;
  reject_reason: string | null;
  attempts: number;
  last_error: string | null;
  created_at: string;
}

const SUBMISSION_STATUS: Record<string, string> = {
  built: "Montada, esperando o envio",
  sent: "Enviada, esperando a Anvisa",
  accepted: "Aceita",
  rejected: "Recusada",
};
const momentText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });
const kindText = (row: SubmissionRow) => (row.kind === "inventory" ? "Inventário inicial" : "Movimentações");

const SUBMISSION_COLUMNS: DataTableColumn<SubmissionRow>[] = [
  textColumn("kind", "Remessa", kindText),
  {
    ...dateColumn<SubmissionRow>("period", "Período", (row) => row.period_start, dayText),
    text: (row) => `${dayText(row.period_start)} a ${dayText(row.period_end)}`,
  },
  numberColumn("movements", "Movimentações", (row) => row.movement_count),
  {
    ...textColumn<SubmissionRow>("status", "Situação", (row) =>
      [SUBMISSION_STATUS[row.status], row.reject_reason, row.last_error && `Última tentativa: ${row.last_error}`].filter(Boolean).join(" "),
    ),
    sort: (row) => SUBMISSION_STATUS[row.status],
    render: (row) => (
      <>
        {SUBMISSION_STATUS[row.status]}
        {row.reject_reason && <small className={styles.warning}>{row.reject_reason}</small>}
        {row.last_error && <small className={styles.warning}>Última tentativa: {row.last_error}</small>}
      </>
    ),
  },
  dateColumn("sent_at", "Enviada em", (row) => row.sent_at, momentText),
  dateColumn("result_at", "Resposta em", (row) => row.result_at, momentText),
  textColumn("protocol", "Protocolo", (row) => row.protocol),
  {
    id: "file",
    label: "Arquivo",
    text: () => "",
    sort: () => 0,
    render: (row) => (row.status !== "built" ? <a href={`/sngpc/remessas/${row.id}/xml`}>Baixar o arquivo</a> : null),
  },
];

/** As remessas ao SNGPC na tabela padrão; a recusada fica com a linha em outra cor. */
export function SubmissionTable({ rows, userId, resetKey }: { rows: SubmissionRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={SUBMISSION_COLUMNS}
      storageKey={`suri.tabela.sngpc-remessas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "period", desc: true }}
      resetKey={resetKey}
      itemLabel={["remessa", "remessas"]}
      emptyText="Nenhuma remessa ainda."
      rowTone={(row) => (row.status === "rejected" ? "warning" : undefined)}
    />
  );
}

const movementText = (row: SngpcMovement) =>
  [KIND[row.kind] ?? row.kind, row.counterpart, row.loss_reason && LOSS_REASON[row.loss_reason], row.prescription && prescriptionText(row.prescription)]
    .filter(Boolean)
    .join(" ");

/**
 * As movimentações já tratadas (conferidas, aceitas, recusadas, ignoradas) na tabela padrão.
 * [checked] troca a última coluna: quem conferiu, ou o motivo; [reopen] mostra o botão de reabrir.
 */
export function MovementTable({
  rows,
  userId,
  resetKey,
  checked,
  reopen,
}: {
  rows: SngpcMovement[];
  userId: string;
  resetKey: string;
  checked: boolean;
  reopen: boolean;
}) {
  const columns = useMemo<DataTableColumn<SngpcMovement>[]>(
    () => [
      dateColumn("reported_on", "Data", (row) => row.reported_on, dayText),
      {
        ...textColumn<SngpcMovement>("kind", "Movimentação", movementText),
        render: (row) => (
          <>
            {KIND[row.kind] ?? row.kind}
            {row.counterpart && <small>{row.counterpart}</small>}
            {row.loss_reason && <small>{LOSS_REASON[row.loss_reason]}</small>}
            {row.prescription && <small>{prescriptionText(row.prescription)}</small>}
          </>
        ),
      },
      numberColumn("product_code", "Código", (row) => row.product_code, (code) => String(code), { numeric: false, hidden: true }),
      textColumn("product", "Produto", (row) => row.product_name),
      textColumn("batch", "Lote", (row) => row.batch_number ?? "Sem lote"),
      textColumn("ms", "Registro MS", (row) => row.ms_registration),
      numberColumn("quantity", "Quantidade", (row) => row.quantity, quantityText),
      ...(checked
        ? [
            textColumn<SngpcMovement>("confirmed_by", "Conferência", (row) => row.confirmed_by_name),
            dateColumn<SngpcMovement>("send_on", "Envio em", (row) => row.send_on, dayText),
          ]
        : [
            {
              ...textColumn<SngpcMovement>("reason", "Motivo", (row) => row.status_reason),
              render: (row: SngpcMovement) => (
                <>
                  {row.status_reason}
                  {reopen && <ReopenButton movementId={row.id} />}
                </>
              ),
            },
          ]),
    ],
    [checked, reopen],
  );
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.sngpc-${checked ? "conferidas" : "motivo"}.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "reported_on", desc: true }}
      resetKey={resetKey}
      itemLabel={["movimentação", "movimentações"]}
      emptyText="Nenhuma movimentação."
    />
  );
}
