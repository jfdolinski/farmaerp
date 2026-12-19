"use client";

import { DataTable, type DataTableColumn } from "../../shell/data-table";
import { dateColumn, textColumn } from "../../shell/data-table-columns";
import { dateTimeText } from "../../vendas/labels";

export interface RequestRow {
  id: string;
  createdAt: string;
  expiresAt: string;
  status: "pending" | "approved" | "denied" | "used" | "expired" | "canceled";
  branchName: string;
  terminalName: string;
  requesterName: string;
  operation: string;
  limitName: string | null;
  unit: "percent" | "money" | null;
  value: number | null;
  description: string;
  coversLimit: boolean;
  answeredByName: string | null;
  answeredAt: string | null;
  reason: string | null;
}

const STATUS: Record<RequestRow["status"], string> = {
  pending: "Aguardando",
  approved: "Liberado (ainda não usado)",
  used: "Liberado e usado",
  denied: "Recusado",
  expired: "Liberado, mas venceu sem uso",
  canceled: "Cancelado pelo caixa",
};

export const amount = (row: RequestRow) => {
  if (row.value === null) return "";
  return row.unit === "percent"
    ? `${Number(row.value).toLocaleString("pt-BR")}%`
    : Number(row.value).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
};

const COLUMNS: DataTableColumn<RequestRow>[] = [
  dateColumn("answered_at", "Respondido em", (row) => row.answeredAt, dateTimeText),
  {
    ...textColumn<RequestRow>("operation", "Pedido", (row) => `${row.operation} ${row.description}`),
    render: (row) => (
      <>
        {row.operation}
        <small>{row.description}</small>
      </>
    ),
  },
  textColumn("branch", "Filial", (row) => row.branchName),
  textColumn("terminal", "Terminal", (row) => row.terminalName, { hidden: true }),
  { id: "value", label: "Valor", text: amount, sort: (row) => row.value ?? 0 },
  textColumn("requester", "Pediu", (row) => row.requesterName),
  textColumn("answered_by", "Respondeu", (row) => row.answeredByName),
  {
    ...textColumn<RequestRow>("status", "Situação", (row) => [STATUS[row.status], row.reason].filter(Boolean).join(" ")),
    render: (row) => (
      <>
        {STATUS[row.status]}
        {row.reason && <small>{row.reason}</small>}
      </>
    ),
  },
];

/** Os pedidos de liberação já respondidos na tabela padrão. */
export function AnsweredTable({ rows, userId }: { rows: RequestRow[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.pedidos-de-liberacao.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "answered_at", desc: true }}
      itemLabel={["pedido", "pedidos"]}
      emptyText="Nenhum pedido respondido."
    />
  );
}
