"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { CardActions, type QuoteCard } from "./ui";

const COLUMNS: DataTableColumn<QuoteCard>[] = [
  numberColumn("number", "Plaquinha", (card) => card.number, (value) => String(value)),
  textColumn("label", "Nome", (card) => card.label),
  {
    id: "status",
    label: "Situação",
    text: (card) => (card.active ? "Ligada" : "Desligada"),
    sort: (card) => (card.active ? 0 : 1),
    render: (card) => <span className={`${styles.badge} ${card.active ? styles.active : styles.revoked}`}>{card.active ? "Ligada" : "Desligada"}</span>,
  },
  textColumn("open_quote", "Orçamento aberto", (card) => (card.open_quote ? `${card.open_quote.code} · ${card.open_quote.seller_name}` : "Livre")),
  { id: "actions", label: "Ações", text: () => "", sort: () => 0, render: (card) => <CardActions card={card} /> },
];

/** As plaquinhas da filial na tabela padrão. */
export function CardTable({ rows, userId, resetKey }: { rows: QuoteCard[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.plaquinhas.${userId}`}
      rowKey={(card) => card.id}
      defaultSort={{ id: "number", desc: false }}
      resetKey={resetKey}
      itemLabel={["plaquinha", "plaquinhas"]}
      emptyText="Nenhuma plaquinha nesta filial."
    />
  );
}
