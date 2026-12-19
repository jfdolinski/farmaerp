"use client";

import Link from "next/link";
import calc from "../produtos/curva-abc/calculadora/calculator.module.css";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { money, type OrderRow, STATUS_LABEL } from "./logic";

const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const waiting = (order: OrderRow) => order.status === "sent" || order.status === "partial";

const COLUMNS: DataTableColumn<OrderRow>[] = [
  {
    id: "number",
    label: "Pedido",
    text: (order) => `nº ${order.number}`,
    sort: (order) => order.number,
    render: (order) => <Link href={`/pedidos-de-compra/${order.id}`}>nº {order.number}</Link>,
  },
  { id: "supplier", label: "Fornecedor", text: (order) => order.supplierName, sort: (order) => order.supplierName },
  {
    id: "status",
    label: "Situação",
    text: (order) => STATUS_LABEL[order.status],
    sort: (order) => STATUS_LABEL[order.status],
    render: (order) => <span className={calc.status}>{STATUS_LABEL[order.status]}</span>,
  },
  { id: "products", label: "Produtos", numeric: true, text: (order) => String(order.products), sort: (order) => order.products },
  {
    id: "pending",
    label: "Falta chegar",
    numeric: true,
    text: (order) => (waiting(order) ? `${order.pending} de ${order.products}` : ""),
    sort: (order) => (waiting(order) ? order.pending : -1),
  },
  { id: "total", label: "Total estimado", numeric: true, text: (order) => money(order.total), sort: (order) => order.total },
  { id: "created_at", label: "Gravado em", text: (order) => day(order.createdAt), sort: (order) => order.createdAt },
  { id: "sent_at", label: "Enviado em", text: (order) => (order.sentAt ? day(order.sentAt) : ""), sort: (order) => order.sentAt ?? "" },
];

/** Os pedidos de compra da filial na tabela padrão. */
export function OrderTable({ rows, userId, resetKey }: { rows: OrderRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.pedidos-de-compra.${userId}`}
      rowKey={(order) => order.id}
      defaultSort={{ id: "number", desc: true }}
      resetKey={resetKey}
      itemLabel={["pedido", "pedidos"]}
      emptyText="Nenhum pedido de compra com este filtro."
    />
  );
}
