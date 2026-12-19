"use client";

import Link from "next/link";
import { dateText } from "../contas-a-pagar/format";
import { type ExpenseMailList, type ExpenseMailRow, mailNote, monthText } from "../despesas/format";
import { MailFiles } from "../despesas/mail-files";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { LinkMailForm, ResolveMailForm } from "./ui";

const OUTCOME_LABELS: Record<ExpenseMailRow["outcome"], string> = {
  updated: "Despesa atualizada", unchanged: "Confere", diverged: "Valor diferente", unread: "Não lida", unlinked: "Sem despesa",
};
const expenseText = (mail: ExpenseMailRow) => (mail.expense ? `${mail.expense.type_name}: ${mail.expense.supplier_name} · ${monthText(mail.expense.month)}` : "");

/** As faturas que chegaram por e-mail na tabela padrão; a pendente fica com a linha em outra cor. */
export function MailTable({ data, userId, resetKey }: { data: ExpenseMailList; userId: string; resetKey: string }) {
  const columns: DataTableColumn<ExpenseMailRow>[] = [
    { id: "received_at", label: "Chegou em", text: (mail) => dateText(mail.received_at.slice(0, 10)), sort: (mail) => mail.received_at },
    { id: "branch", label: "Filial", text: (mail) => mail.branch_name, sort: (mail) => mail.branch_name },
    { id: "sender", label: "Remetente", text: (mail) => mail.sender_email, sort: (mail) => mail.sender_email },
    {
      id: "outcome",
      label: "Situação",
      text: (mail) => `${OUTCOME_LABELS[mail.outcome]}${mail.resolved && mail.resolved_by_name ? ` conferida por ${mail.resolved_by_name}` : ""}`,
      sort: (mail) => OUTCOME_LABELS[mail.outcome],
      render: (mail) => (
        <>
          {OUTCOME_LABELS[mail.outcome]}
          {mail.resolved && mail.resolved_by_name && <small className={styles.hint}> conferida por {mail.resolved_by_name}</small>}
        </>
      ),
    },
    { id: "document", label: "Documento", text: (mail) => mail.document_number ?? "", sort: (mail) => mail.document_number ?? "" },
    {
      id: "expense",
      label: "Despesa",
      text: expenseText,
      sort: expenseText,
      render: (mail) => (mail.expense ? <Link href={`/despesas?mes=${mail.expense.month}`}>{expenseText(mail)}</Link> : "—"),
    },
    {
      id: "note",
      label: "Fatura",
      text: mailNote,
      sort: mailNote,
      render: (mail) => (
        <>
          <p className={mail.resolved ? undefined : styles.warning}>{mailNote(mail)}</p>
          <p>
            <MailFiles files={mail.files} />
          </p>
          {!mail.resolved && mail.can_manage && (
            <>
              {mail.outcome === "unlinked" && <LinkMailForm mail={mail} expenses={data.expenses} />}
              <ResolveMailForm mail={mail} />
            </>
          )}
        </>
      ),
    },
  ];
  return (
    <DataTable
      rows={data.rows}
      columns={columns}
      storageKey={`suri.tabela.faturas-por-email.${userId}`}
      rowKey={(mail) => mail.id}
      defaultSort={{ id: "received_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["fatura", "faturas"]}
      emptyText="Nenhuma fatura aqui."
    />
  );
}
