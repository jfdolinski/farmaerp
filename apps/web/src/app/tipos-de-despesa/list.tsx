"use client";

import type { ExpenseOptions } from "../despesas/format";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { TypeActions } from "./ui";

type ExpenseType = ExpenseOptions["types"][number];

const COLUMNS: DataTableColumn<ExpenseType>[] = [
  { id: "name", label: "Tipo", text: (type) => type.name, sort: (type) => type.name },
  { id: "expenses", label: "Despesas lançadas", numeric: true, text: (type) => String(type.expenses), sort: (type) => type.expenses },
  {
    id: "status",
    label: "Situação",
    text: (type) => (type.is_active ? "Ativo" : "Desativado"),
    sort: (type) => (type.is_active ? 0 : 1),
    render: (type) => <span className={`${styles.badge} ${type.is_active ? styles.active : styles.revoked}`}>{type.is_active ? "Ativo" : "Desativado"}</span>,
  },
  {
    id: "required",
    label: "Obrigatória para as filiais",
    text: (type) => (type.is_required ? "Sim" : "Não"),
    sort: (type) => (type.is_required ? 0 : 1),
  },
  { id: "actions", label: "Ações", text: () => "", sort: () => 0, render: (type) => <TypeActions type={type} /> },
];

/** Os tipos de despesa na tabela padrão. */
export function TypeTable({ rows, userId }: { rows: ExpenseType[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.tipos-de-despesa.${userId}`}
      rowKey={(type) => type.id}
      defaultSort={{ id: "name", desc: false }}
      itemLabel={["tipo", "tipos"]}
      emptyText="Nenhum tipo de despesa."
    />
  );
}
