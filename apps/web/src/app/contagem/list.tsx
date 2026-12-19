"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { accuracyText, dayText, STATUS_LABELS } from "./labels";

export interface SampleCountRow {
  id: string;
  name: string;
  branchName: string;
  assigneeName: string;
  dueOn: string;
  status: string;
  items: number;
  counted: number;
  matched: number;
  pendingReview: number;
}

const statusText = (count: SampleCountRow) => STATUS_LABELS[count.status] ?? count.status;
const reviewText = (count: SampleCountRow) => (count.status !== "closed" && count.pendingReview > 0 ? `${count.pendingReview} diferença(s)` : "");

const COLUMNS: DataTableColumn<SampleCountRow>[] = [
  { id: "due_on", label: "Dia", text: (count) => dayText(count.dueOn), sort: (count) => count.dueOn },
  { id: "name", label: "Contagem", text: (count) => count.name, sort: (count) => count.name },
  { id: "branch", label: "Filial", text: (count) => count.branchName, sort: (count) => count.branchName },
  { id: "assignee", label: "Quem conta", text: (count) => count.assigneeName, sort: (count) => count.assigneeName },
  {
    id: "status",
    label: "Situação",
    text: (count) => `${statusText(count)} ${reviewText(count)}`.trim(),
    sort: statusText,
    render: (count) => (
      <>
        {statusText(count)}
        {reviewText(count) && <small className={styles.hint}> · {reviewText(count)}</small>}
      </>
    ),
  },
  { id: "counted", label: "Contados", numeric: true, text: (count) => `${count.counted} de ${count.items}`, sort: (count) => count.counted },
  {
    id: "accuracy",
    label: "Acuracidade",
    numeric: true,
    text: (count) => accuracyText(count.matched, count.counted),
    sort: (count) => (count.counted > 0 ? count.matched / count.counted : -1),
  },
  {
    id: "open",
    label: "Abrir",
    text: (count) => (count.status === "closed" ? "Ver" : "Conferir"),
    sort: (count) => (count.status === "closed" ? 1 : 0),
    render: (count) => <Link href={`/contagem/${count.id}`}>{count.status === "closed" ? "Ver" : "Conferir"}</Link>,
  },
];

/** As contagens por amostra na tabela padrão. */
export function SampleCountTable({ rows, userId }: { rows: SampleCountRow[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.contagens.${userId}`}
      rowKey={(count) => count.id}
      defaultSort={{ id: "due_on", desc: true }}
      itemLabel={["contagem", "contagens"]}
      emptyText="Nenhuma contagem gerada ainda."
    />
  );
}
