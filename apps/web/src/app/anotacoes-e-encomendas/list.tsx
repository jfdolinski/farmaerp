"use client";

import Link from "next/link";
import calc from "../produtos/curva-abc/calculadora/calculator.module.css";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { customerText, KIND_LABEL, needsAttention, type PurchaseRequest, statusLabel } from "./logic";
import { RequestActions } from "./ui";

const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const number = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 3 });

const COLUMNS: DataTableColumn<PurchaseRequest>[] = [
  {
    id: "kind",
    label: "Tipo",
    text: (row) => KIND_LABEL[row.kind],
    sort: (row) => KIND_LABEL[row.kind],
    render: (row) => <span className={row.kind === "customer_order" ? `${styles.badge} ${styles.pending}` : calc.status}>{KIND_LABEL[row.kind]}</span>,
  },
  { id: "code", label: "Código", numeric: true, text: (row) => String(row.code), sort: (row) => Number(row.code) || 0 },
  {
    id: "product",
    label: "Produto",
    text: (row) => row.name,
    sort: (row) => row.name,
    render: (row) => <Link href={`/produtos/${row.productId}?aba=estoque`}>{row.name}</Link>,
  },
  { id: "quantity", label: "Quantidade", numeric: true, text: (row) => (row.quantity === null ? "" : number(row.quantity)), sort: (row) => row.quantity ?? 0 },
  { id: "customer", label: "Cliente", text: customerText, sort: customerText },
  {
    id: "note",
    label: "Recado",
    text: (row) => [row.note, row.dismissReason && `Dispensada: ${row.dismissReason}`].filter(Boolean).join(" "),
    sort: (row) => row.note ?? "",
    render: (row) => (
      <>
        {row.note ?? "—"}
        {row.dismissReason && (
          <>
            <br />
            <small>Dispensada: {row.dismissReason}</small>
          </>
        )}
      </>
    ),
  },
  {
    id: "status",
    label: "Situação",
    text: (row) => `${statusLabel(row)}${row.orderId && row.orderNumber !== null ? ` Pedido nº ${row.orderNumber}` : ""}`,
    sort: statusLabel,
    render: (row) => (
      <>
        {needsAttention(row) ? <strong className={styles.warning}>{statusLabel(row)}</strong> : statusLabel(row)}
        {row.orderId && row.orderNumber !== null && (
          <>
            <br />
            <small>
              <Link href={`/pedidos-de-compra/${row.orderId}`}>Pedido nº {row.orderNumber}</Link>
            </small>
          </>
        )}
      </>
    ),
  },
  { id: "stock", label: "Estoque", numeric: true, text: (row) => number(row.stock), sort: (row) => row.stock },
  { id: "requested_by", label: "Lançado por", text: (row) => row.requestedBy ?? "", sort: (row) => row.requestedBy ?? "" },
  { id: "created_at", label: "Lançado em", text: (row) => day(row.createdAt), sort: (row) => row.createdAt },
  { id: "actions", label: "Ações", text: () => "", sort: () => 0, render: (row) => <RequestActions request={row} /> },
];

/** As anotações e encomendas da filial na tabela padrão. */
export function RequestTable({ rows, userId, resetKey }: { rows: PurchaseRequest[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.anotacoes-e-encomendas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["lançamento", "lançamentos"]}
      emptyText="Nenhuma anotação ou encomenda com este filtro."
    />
  );
}
