"use client";

import { brl } from "../contas-a-pagar/format";
import { type ExpenseOptions, type ExpenseSchedule, monthText } from "../despesas/format";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { ScheduleForm } from "./ui";

const allocationText = (schedule: ExpenseSchedule) => schedule.allocations.map((item) => `${item.branch_name} ${item.percent.toLocaleString("pt-BR")}%`).join(", ");
const periodText = (schedule: ExpenseSchedule) => `de ${monthText(schedule.starts_on)}${schedule.ends_on ? ` até ${monthText(schedule.ends_on)}` : ", sem fim"}`;

/** As programações na tabela padrão, com o formulário de alterar em cada linha. */
export function ScheduleTable({ rows, options, month, userId }: { rows: ExpenseSchedule[]; options: ExpenseOptions | null; month: string; userId: string }) {
  const columns: DataTableColumn<ExpenseSchedule>[] = [
    { id: "type", label: "Tipo", text: (row) => row.type_name, sort: (row) => row.type_name },
    { id: "description", label: "Descrição", text: (row) => row.description ?? "", sort: (row) => row.description ?? "" },
    { id: "supplier", label: "Fornecedor", text: (row) => row.supplier_name, sort: (row) => row.supplier_name },
    { id: "branch", label: "Filial que paga", text: (row) => row.branch_name, sort: (row) => row.branch_name },
    { id: "allocations", label: "Rateio", text: allocationText, sort: allocationText },
    { id: "due_day", label: "Vence no dia", numeric: true, text: (row) => String(row.due_day), sort: (row) => row.due_day },
    { id: "amount", label: "Valor", numeric: true, text: (row) => brl(row.amount), sort: (row) => row.amount },
    { id: "amount_kind", label: "Tipo do valor", text: (row) => (row.amount_kind === "fixed" ? "Fixo" : "Variável"), sort: (row) => row.amount_kind },
    { id: "period", label: "Vigência", text: periodText, sort: (row) => row.starts_on },
    { id: "last", label: "Última gerada", text: (row) => (row.last_competence ? monthText(row.last_competence) : ""), sort: (row) => row.last_competence ?? "" },
    { id: "sender", label: "Fatura por e-mail de", hidden: true, text: (row) => row.sender_email ?? "", sort: (row) => row.sender_email ?? "" },
    {
      id: "status",
      label: "Situação",
      text: (row) => (row.is_active ? "Ativa" : "Desativada"),
      sort: (row) => (row.is_active ? 0 : 1),
      render: (row) => <span className={`${styles.badge} ${row.is_active ? styles.active : styles.revoked}`}>{row.is_active ? "Ativa" : "Desativada"}</span>,
    },
    ...(options
      ? [
          {
            id: "edit",
            label: "Alterar",
            text: () => "",
            sort: () => 0,
            render: (row: ExpenseSchedule) => (
              <details>
                <summary>Alterar</summary>
                <ScheduleForm options={options} schedule={row} month={month} />
              </details>
            ),
          },
        ]
      : []),
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.despesas-programadas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "type", desc: false }}
      itemLabel={["programação", "programações"]}
      emptyText="Nenhuma despesa programada ainda."
    />
  );
}
