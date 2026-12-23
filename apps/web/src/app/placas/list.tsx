"use client";

import { type ReactNode, useState } from "react";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { type CardStatus, countBy, dateTimeText, type Filter, FILTERS, matches, STATE_LABEL } from "./logic";
import own from "./placas.module.css";
import { CardActions, type QuoteCard } from "./ui";

const TONE: Record<CardStatus, string> = {
  available: styles.active,
  in_use: styles.offline,
  not_returned: styles.pending,
  lost: styles.revoked,
  damaged: styles.revoked,
  off: styles.offline,
};
const ORDER: CardStatus[] = ["not_returned", "lost", "in_use", "available", "damaged", "off"];

const COLUMNS: DataTableColumn<QuoteCard>[] = [
  numberColumn("number", "Plaquinha", (card) => card.number, (value) => String(value)),
  textColumn("label", "Nome", (card) => card.label),
  {
    id: "status",
    label: "Situação",
    text: (card) => STATE_LABEL[card.state],
    sort: (card) => ORDER.indexOf(card.state),
    render: (card) => <span className={`${styles.badge} ${TONE[card.state]}`}>{STATE_LABEL[card.state]}</span>,
  },
  textColumn("open_quote", "Orçamento", (card) => card.open_quote?.code),
  textColumn("seller", "Vendedor", (card) => card.open_quote?.seller_name),
  dateColumn("since", "Desde", (card) => card.marked_at ?? card.open_quote?.quoted_at, dateTimeText),
  textColumn("marked_by", "Marcada por", (card) => card.marked_by),
  textColumn("note", "Observação", (card) => card.note),
  { id: "actions", label: "Ações", text: () => "", sort: () => 0, render: (card) => <CardActions card={card} /> },
];

/** O resumo da filial (cada número filtra a tabela), a conferência e a tabela das plaquinhas. */
export function CardBoard({ rows, userId, children }: { rows: QuoteCard[]; userId: string; children: ReactNode }) {
  const [filter, setFilter] = useState<Filter>("all");
  const count = countBy(rows);
  const tone = (id: Filter) => (count[id] === 0 ? undefined : id === "not_returned" ? "warning" : id === "lost" ? "danger" : undefined);
  return (
    <>
      <div className={own.summary} role="group" aria-label="Filtrar pela situação">
        {FILTERS.map(({ id, label }) => (
          <button key={id} type="button" aria-pressed={filter === id} data-tone={tone(id)} onClick={() => setFilter(id)}>
            <strong>{count[id]}</strong>
            {label}
          </button>
        ))}
      </div>
      {children}
      <section className={styles.card}>
        <DataTable
          rows={rows.filter((card) => matches(card.state, filter))}
          columns={COLUMNS}
          storageKey={`suri.tabela.plaquinhas.${userId}`}
          rowKey={(card) => card.id}
          defaultSort={{ id: "number", desc: false }}
          resetKey={filter}
          itemLabel={["plaquinha", "plaquinhas"]}
          emptyText="Nenhuma plaquinha nesta situação."
        />
      </section>
    </>
  );
}
