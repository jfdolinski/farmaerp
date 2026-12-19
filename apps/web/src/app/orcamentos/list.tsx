"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import { brl, dateTimeText } from "../vendas/labels";
import { QUOTE_STATUS_LABELS } from "./labels";

export interface QuoteRow {
  id: string;
  code: string;
  branch_name: string;
  /** Vazios no pedido do Flow (sem terminal nem vendedor). */
  terminal_name: string | null;
  seller_name: string | null;
  customer_name: string | null;
  card_number: number | null;
  source: "pdv" | "flow";
  fulfillment: "pickup" | "delivery" | null;
  status: string;
  quoted_at: string;
  expires_at: string;
  total: string;
  item_count: number;
  sale_id: string | null;
  sale_code: string | null;
}

const originText = (row: QuoteRow) => (row.source === "flow" ? `Pedido do Flow · ${row.fulfillment === "delivery" ? "entrega" : "retirada na loja"}` : "PDV");

const COLUMNS: DataTableColumn<QuoteRow>[] = [
  { ...textColumn<QuoteRow>("code", "Orçamento", (row) => row.code), render: (row) => <Link href={`/orcamentos/${row.id}`}>{row.code}</Link> },
  numberColumn("card", "Plaquinha", (row) => row.card_number),
  textColumn("origin", "Origem", originText),
  dateColumn("quoted_at", "Quando", (row) => row.quoted_at, dateTimeText),
  dateColumn("expires_at", "Vale até", (row) => row.expires_at, dateTimeText),
  textColumn("branch", "Filial", (row) => row.branch_name),
  textColumn("terminal", "Terminal", (row) => row.terminal_name ?? "Flow"),
  textColumn("seller", "Vendedor", (row) => row.seller_name),
  textColumn("customer", "Cliente", (row) => row.customer_name ?? "Não identificado"),
  numberColumn("items", "Itens", (row) => row.item_count),
  numberColumn("total", "Total", (row) => row.total, brl),
  textColumn("status", "Situação", (row) => QUOTE_STATUS_LABELS[row.status] ?? row.status),
  {
    ...textColumn<QuoteRow>("sale", "Venda", (row) => row.sale_code),
    render: (row) => (row.sale_id ? <Link href={`/vendas/${row.sale_id}`}>{row.sale_code}</Link> : null),
  },
];

/** Os orçamentos do período na tabela padrão. */
export function QuoteTable({ rows, userId, resetKey }: { rows: QuoteRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.orcamentos.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "quoted_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["orçamento", "orçamentos"]}
      emptyText="Nenhum orçamento com estes filtros."
    />
  );
}
