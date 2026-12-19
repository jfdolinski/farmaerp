"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { dateTimeText } from "../vendas/labels";

export interface MailMessageRow {
  id: string;
  received_at: string | null;
  read_at: string;
  outcome: "imported" | "duplicate" | "ignored" | "problem";
  xml_count: number;
  imported_count: number;
  invoice_ids: string[];
  reason_code: string | null;
}

/** A mensagem com os textos já prontos (o catálogo de erros é lido no servidor). */
export interface MailMessageView extends MailMessageRow {
  outcome_text: string;
  reason_text: string | null;
}

const OUTCOME_CLASS: Record<MailMessageRow["outcome"], "active" | "pending" | "revoked"> = {
  imported: "active",
  duplicate: "active",
  ignored: "pending",
  problem: "revoked",
};

const COLUMNS: DataTableColumn<MailMessageView>[] = [
  dateColumn("received_at", "Recebida", (row) => row.received_at, dateTimeText),
  dateColumn("read_at", "Lida em", (row) => row.read_at, dateTimeText),
  {
    ...textColumn<MailMessageView>("outcome", "Resultado", (row) => [row.outcome_text, row.reason_text].filter(Boolean).join(" ")),
    render: (row) => (
      <>
        <span className={`${styles.badge} ${styles[OUTCOME_CLASS[row.outcome]]}`}>{row.outcome_text}</span>
        {row.reason_text && <small>{row.reason_text}</small>}
      </>
    ),
  },
  numberColumn("xml", "XML", (row) => row.xml_count),
  {
    id: "invoices",
    label: "Notas",
    text: (row) => (row.invoice_ids.length === 0 ? "" : `${row.invoice_ids.length}`),
    sort: (row) => row.invoice_ids.length,
    render: (row) =>
      row.invoice_ids.map((id, index) => (
        <span key={id}>
          {index > 0 && ", "}
          <Link href={`/notas/${id}`}>Nota {index + 1}</Link>
        </span>
      )),
  },
];

/** As mensagens com XML lidas da caixa da filial, na tabela padrão. */
export function MailMessageTable({ rows, userId, resetKey }: { rows: MailMessageView[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.email-notas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "received_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["mensagem", "mensagens"]}
      emptyText="Nenhuma mensagem com XML lida ainda."
      rowTone={(row) => (row.outcome === "problem" ? "warning" : undefined)}
    />
  );
}
