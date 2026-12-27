"use client";

import Link from "next/link";
import { brl } from "../contas-a-pagar/format";
import { monthText, TAX_LABELS, type TaxKind } from "../despesas/format";
import { DataTable, type DataTableColumn } from "../shell/data-table";

export interface TaxCreditRow {
  id: string;
  expense_id: string;
  /** Mês da competência (o do crédito). */
  month: string;
  /** Mês do vencimento: onde a despesa aparece na tela de Despesas. */
  due_month: string;
  branch_name: string;
  type_name: string;
  supplier_name: string;
  description: string | null;
  document_number: string | null;
  expense_amount: number;
  kind: TaxKind;
  base: number | null;
  rate: number | null;
  amount: number;
  creditable: boolean;
  source: "manual" | "xml";
}

const rateText = (row: TaxCreditRow) => (row.rate === null ? "" : `${row.rate.toLocaleString("pt-BR", { maximumFractionDigits: 4 })}%`);

const COLUMNS: DataTableColumn<TaxCreditRow>[] = [
  {
    id: "month",
    label: "Mês",
    text: (row) => monthText(row.month),
    sort: (row) => row.month,
    render: (row) => <Link href={`/despesas?mes=${row.due_month}`}>{monthText(row.month)}</Link>,
  },
  { id: "type", label: "Tipo de despesa", text: (row) => row.type_name, sort: (row) => row.type_name },
  { id: "supplier", label: "Fornecedor", text: (row) => row.supplier_name, sort: (row) => row.supplier_name },
  { id: "branch", label: "Filial", text: (row) => row.branch_name, sort: (row) => row.branch_name },
  { id: "document", label: "Documento", text: (row) => row.document_number ?? "", sort: (row) => row.document_number ?? "" },
  { id: "expense_amount", label: "Valor da despesa", numeric: true, text: (row) => brl(row.expense_amount), sort: (row) => row.expense_amount },
  { id: "kind", label: "Imposto", text: (row) => TAX_LABELS[row.kind], sort: (row) => TAX_LABELS[row.kind] },
  { id: "source", label: "Origem", text: (row) => (row.source === "xml" ? "Do XML" : "Digitado"), sort: (row) => row.source },
  { id: "base", label: "Base", numeric: true, text: (row) => (row.base === null ? "" : brl(row.base)), sort: (row) => row.base ?? 0 },
  { id: "rate", label: "Alíquota", numeric: true, text: rateText, sort: (row) => row.rate ?? 0 },
  { id: "amount", label: "Valor", numeric: true, text: (row) => brl(row.amount), sort: (row) => row.amount },
  { id: "creditable", label: "Crédito", text: (row) => (row.creditable ? "Sim" : "Não"), sort: (row) => (row.creditable ? 0 : 1) },
];

/** As despesas de origem dos créditos na tabela padrão. */
export function TaxCreditTable({ rows, userId, resetKey }: { rows: TaxCreditRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.creditos-tributarios.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "month", desc: true }}
      resetKey={resetKey}
      itemLabel={["imposto", "impostos"]}
      emptyText="Nenhum imposto informado."
    />
  );
}
