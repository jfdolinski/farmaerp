"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, textColumn } from "../shell/data-table-columns";
import { dateTimeText } from "../vendas/labels";

export interface ReleaseRow {
  id: string;
  created_at: string;
  branch_name: string;
  action: string;
  limit_name: string;
  unit: "percent" | "money";
  value: string;
  requester_limit: string | null;
  releaser_limit: string | null;
  requested_by_name: string | null;
  released_by_name: string;
  reason: string;
  reference_id: string | null;
}

export const ACTIONS: Record<string, string> = {
  "stock.loss": "Perda de estoque",
  "stock.adjust": "Ajuste de estoque",
  "stock.count": "Inventário",
  "purchases.cost": "Custo da nota de compra",
  "sales.discount": "Desconto na venda",
  "cash.withdrawal": "Sangria do caixa",
  "credit.discount": "Desconto no recebimento do crediário",
  "credit.rounding": "Arredondamento no recebimento do crediário",
  "credit.waive_charges": "Multa e juros retirados do crediário",
};

const amount = (row: ReleaseRow, value: string | null) => {
  if (value === null) return "sem limite";
  return row.unit === "percent"
    ? `${Number(value).toLocaleString("pt-BR")}%`
    : Number(value).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
};
const limitText = (row: ReleaseRow) =>
  row.action === "purchases.cost"
    ? `custo médio ${amount(row, row.requester_limit)}`
    : row.action === "credit.waive_charges"
      ? "quem pediu não tem a permissão"
      : `limite de quem pediu ${amount(row, row.requester_limit)}, de quem liberou ${amount(row, row.releaser_limit)}`;

const COLUMNS: DataTableColumn<ReleaseRow>[] = [
  dateColumn("created_at", "Quando", (row) => row.created_at, dateTimeText),
  {
    ...textColumn<ReleaseRow>("action", "Operação", (row) => ACTIONS[row.action] ?? row.action),
    render: (row) => (
      <>
        {ACTIONS[row.action] ?? row.action}
        {row.action === "purchases.cost" && row.reference_id && (
          <small>
            <Link href={`/notas/${row.reference_id}`}>Ver nota</Link>
          </small>
        )}
      </>
    ),
  },
  textColumn("branch", "Filial", (row) => row.branch_name),
  {
    id: "value",
    label: "Valor",
    text: (row) => `${amount(row, row.value)} ${limitText(row)}`,
    sort: (row) => Number(row.value) || 0,
    render: (row) => (
      <>
        {amount(row, row.value)}
        <small>{limitText(row)}</small>
      </>
    ),
  },
  textColumn("requested_by", "Pediu", (row) => row.requested_by_name),
  textColumn("released_by", "Liberou", (row) => row.released_by_name),
  textColumn("reason", "Motivo", (row) => row.reason),
];

/** As liberações do período na tabela padrão. */
export function ReleaseTable({ rows, userId, resetKey }: { rows: ReleaseRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.liberacoes.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["liberação", "liberações"]}
      emptyText="Nenhuma liberação neste período."
    />
  );
}
