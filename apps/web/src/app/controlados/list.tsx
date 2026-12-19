"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { dateTimeText } from "../vendas/labels";

export interface DispensingRow {
  id: string;
  sale_id: string;
  sale_code: string;
  sold_at: string;
  branch_name: string;
  product_code: number;
  product_name: string;
  controlled_class: string;
  batch_number: string | null;
  quantity: string;
  status: "complete" | "pending";
  pending_reason: string | null;
  prescription_type: string | null;
  prescription_number: string | null;
  prescription_date: string | null;
  prescriber: string | null;
  buyer_name: string | null;
  buyer_document_masked: string | null;
  pharmacist_name: string;
}

const TYPE_LABELS: Record<string, string> = {
  notification_a: "Notificação A (amarela)",
  notification_b: "Notificação B (azul)",
  notification_b2: "Notificação B2",
  notification_retinoid: "Notificação de retinoide",
  notification_thalidomide: "Notificação de talidomida",
  special_control: "Receita de controle especial",
  antimicrobial: "Receita de antimicrobiano",
};
const dayText = (value: string) => value.split("-").reverse().join("/");
const typeText = (row: DispensingRow) => (row.prescription_type ? (TYPE_LABELS[row.prescription_type] ?? row.prescription_type) : "");
const text = (id: string, label: string, value: (row: DispensingRow) => string | null, hidden = false): DataTableColumn<DispensingRow> => ({
  id,
  label,
  hidden,
  text: (row) => value(row) ?? "",
  sort: (row) => value(row) ?? "",
});

const COLUMNS: DataTableColumn<DispensingRow>[] = [
  {
    id: "sale",
    label: "Venda",
    text: (row) => row.sale_code,
    sort: (row) => row.sale_code,
    render: (row) => <Link href={`/vendas/${row.sale_id}`}>{row.sale_code}</Link>,
  },
  { id: "sold_at", label: "Quando", text: (row) => dateTimeText(row.sold_at), sort: (row) => row.sold_at },
  text("branch", "Filial", (row) => row.branch_name),
  { id: "code", label: "Código", numeric: true, text: (row) => String(row.product_code), sort: (row) => row.product_code },
  text("product", "Produto", (row) => row.product_name),
  text("class", "Lista", (row) => row.controlled_class),
  { id: "quantity", label: "Quantidade", numeric: true, text: (row) => Number(row.quantity).toLocaleString("pt-BR"), sort: (row) => Number(row.quantity) },
  text("batch", "Lote", (row) => row.batch_number),
  { id: "prescription_type", label: "Receita", text: typeText, sort: typeText },
  text("prescription_number", "Nº da receita", (row) => row.prescription_number),
  { id: "prescription_date", label: "Data da receita", text: (row) => (row.prescription_date ? dayText(row.prescription_date) : ""), sort: (row) => row.prescription_date ?? "" },
  text("prescriber", "Prescritor", (row) => row.prescriber),
  text("buyer", "Comprador", (row) => row.buyer_name),
  text("buyer_document", "Documento do comprador", (row) => row.buyer_document_masked, true),
  text("pharmacist", "Responsável", (row) => row.pharmacist_name),
  {
    id: "status",
    label: "Situação",
    text: (row) => (row.status === "pending" ? `Pendente ${row.pending_reason ?? ""}`.trim() : "Completa"),
    sort: (row) => (row.status === "pending" ? 0 : 1),
    render: (row) =>
      row.status === "pending" ? (
        <>
          <span className={styles.warning}>Pendente</span>
          <small className={styles.hint}> {row.pending_reason}</small>
        </>
      ) : (
        "Completa"
      ),
  },
];

/** As vendas de controlados na tabela padrão; a pendente fica com a linha em outra cor. */
export function DispensingTable({ rows, userId, resetKey }: { rows: DispensingRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.controlados.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "sold_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["venda", "vendas"]}
      emptyText="Nenhuma venda de controlado no período."
      rowTone={(row) => (row.status === "pending" ? "warning" : undefined)}
    />
  );
}
