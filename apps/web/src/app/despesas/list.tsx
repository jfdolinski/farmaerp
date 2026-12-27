"use client";

import { CopyCode } from "../contas-a-pagar/copy-code";
import Link from "next/link";
import { brl, dateText } from "../contas-a-pagar/format";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { type ExpenseRow, mailNote, STATUS_LABELS, TAX_LABELS } from "./format";
import { MailFiles } from "./mail-files";
import { CancelExpenseForm, ConfirmAmountForm, TaxesForm } from "./ui";

const notes = (row: ExpenseRow) =>
  [row.amount_pending && "valor a confirmar", row.mails.some((mail) => !mail.resolved) && "fatura por e-mail a conferir"].filter(Boolean).join(", ");

/** Parcelas, rateio, impostos, faturas e as ações da despesa. */
function Details({ row }: { row: ExpenseRow }) {
  return (
    <details>
      <summary>Detalhes</summary>
      <ul className={styles.bullets}>
        {row.titles.map((title) => (
          <li key={title.id}>
            Parcela {title.line}: {brl(title.amount)} para {dateText(title.due_date)}
            {title.amount_due !== title.amount &&
              ` (a pagar ${brl(title.amount_due)}: ${[
                title.discount > 0 && `desconto ${brl(title.discount)}`,
                title.surcharge > 0 && `acréscimo ${brl(title.surcharge)}`,
                title.bank_fee > 0 && `taxa de boleto ${brl(title.bank_fee)}`,
              ]
                .filter(Boolean)
                .join(", ")})`}
            {row.status !== "cancelled" &&
              (title.status === "paid"
                ? ` — paga${title.paid_at ? ` em ${dateText(title.paid_at)}` : ""}`
                : title.paid > 0
                  ? ` — pago ${brl(title.paid)}`
                  : title.overdue
                    ? " — vencida"
                    : " — em aberto")}{" "}
            {title.barcode && <CopyCode line={title.barcode} title={`título da parcela ${title.line}`} />}
          </li>
        ))}
      </ul>
      {row.allocations.length > 1 && (
        <p className={styles.hint}>
          Rateio: {row.allocations.map((item) => `${item.branch_name} ${item.percent.toLocaleString("pt-BR")}% (${brl(item.amount)})`).join(", ")}
        </p>
      )}
      {row.taxes.length > 0 && (
        <p className={styles.hint}>
          Impostos: {row.taxes.map((tax) => `${TAX_LABELS[tax.kind]} ${brl(tax.amount)}${tax.creditable ? " (crédito)" : ""}`).join(", ")}
        </p>
      )}
      {row.mails.map((mail) => (
        <p key={mail.id} className={mail.resolved ? styles.hint : styles.warning}>
          Fatura por e-mail em {dateText(mail.received_at.slice(0, 10))}: {mailNote(mail)} <MailFiles files={mail.files} />
        </p>
      ))}
      <p className={styles.hint}>
        {row.scheduled ? "Gerada pela programação em" : "Lançada em"} {dateText(row.created_at.slice(0, 10))}
        {row.created_by_name && ` por ${row.created_by_name}`}.{row.amount_pending && " O valor é uma estimativa: confirme quando a fatura chegar."}
      </p>
      {row.status === "cancelled" && (
        <p className={styles.warning}>
          Cancelada{row.cancelled_by_name && ` por ${row.cancelled_by_name}`}: {row.cancel_reason}
        </p>
      )}
      {row.status !== "cancelled" && row.balance > 0 && (
        <p>
          <Link href={`/contas-a-pagar?fornecedores=${row.supplier_id}&situacao=all`}>Dar baixa no contas a pagar</Link>
        </p>
      )}
      {row.can_manage && row.status !== "cancelled" && (
        <details>
          <summary>{row.taxes.length > 0 ? "Corrigir impostos" : "Informar impostos"}</summary>
          <TaxesForm row={row} />
        </details>
      )}
      {row.can_manage && row.can_adjust && <ConfirmAmountForm row={row} />}
      {row.can_manage && row.status === "open" && <CancelExpenseForm row={row} />}
      {row.can_manage && (row.status === "partial" || row.status === "paid") && (
        <p className={styles.hint}>Para cancelar, estorne antes as baixas no contas a pagar.</p>
      )}
    </details>
  );
}

const COLUMNS: DataTableColumn<ExpenseRow>[] = [
  { id: "type", label: "Tipo", text: (row) => row.type_name, sort: (row) => row.type_name },
  { id: "description", label: "Descrição", text: (row) => row.description ?? "", sort: (row) => row.description ?? "" },
  { id: "supplier", label: "Fornecedor", text: (row) => row.supplier_name, sort: (row) => row.supplier_name },
  { id: "branch", label: "Filial", text: (row) => row.branch_name, sort: (row) => row.branch_name },
  { id: "document", label: "Documento", text: (row) => row.document_number ?? "", sort: (row) => row.document_number ?? "" },
  {
    id: "month_amount",
    label: "Valor no mês",
    numeric: true,
    text: (row) => brl(row.month_amount),
    sort: (row) => row.month_amount,
    render: (row) => (
      <>
        {brl(row.month_amount)}
        {row.titles.length > 1 && <small className={styles.hint}> de {brl(row.amount)}</small>}
      </>
    ),
  },
  { id: "month_balance", label: "Saldo no mês", numeric: true, text: (row) => brl(row.month_balance), sort: (row) => row.month_balance },
  {
    id: "month_due_date",
    label: "Vencimento",
    text: (row) => dateText(row.month_due_date),
    sort: (row) => row.month_due_date,
    render: (row) => (
      <>
        {dateText(row.month_due_date)}
        {row.overdue && <small className={styles.warning}> {row.month_status === "paid" ? "outra parcela vencida" : "vencida"}</small>}
      </>
    ),
  },
  { id: "amount", label: "Valor total", numeric: true, hidden: true, text: (row) => brl(row.amount), sort: (row) => row.amount },
  { id: "amount_due", label: "Total a pagar", numeric: true, hidden: true, text: (row) => brl(row.amount_due), sort: (row) => row.amount_due },
  { id: "paid", label: "Total pago", numeric: true, hidden: true, text: (row) => (row.paid > 0 ? brl(row.paid) : ""), sort: (row) => row.paid },
  { id: "balance", label: "Saldo total", numeric: true, hidden: true, text: (row) => brl(row.balance), sort: (row) => row.balance },
  {
    id: "next_due",
    label: "Próximo vencimento",
    hidden: true,
    text: (row) => (row.next_due && row.status !== "cancelled" ? dateText(row.next_due) : ""),
    sort: (row) => (row.status !== "cancelled" && row.next_due) || "9999",
  },
  {
    id: "status",
    label: "Situação",
    text: (row) => `${STATUS_LABELS[row.month_status]} ${notes(row)}`.trim(),
    sort: (row) => STATUS_LABELS[row.month_status],
    render: (row) => (
      <>
        <span className={`${styles.badge} ${row.month_status === "paid" ? styles.active : row.status === "cancelled" || row.overdue ? styles.revoked : styles.pending}`}>
          {STATUS_LABELS[row.month_status]}
        </span>
        {notes(row) && <small className={styles.warning}> {notes(row)}</small>}
      </>
    ),
  },
  { id: "created_at", label: "Lançada em", hidden: true, text: (row) => dateText(row.created_at.slice(0, 10)), sort: (row) => row.created_at },
  { id: "details", label: "Detalhes", text: () => "", sort: (row) => row.titles.length, render: (row) => <Details row={row} /> },
];

/** As despesas do mês na tabela padrão; a vencida fica com a linha em outra cor. */
export function ExpenseTable({ rows, userId, resetKey }: { rows: ExpenseRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.despesas.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "month_due_date", desc: false }}
      resetKey={resetKey}
      itemLabel={["despesa", "despesas"]}
      emptyText="Nenhuma despesa vencendo neste mês com estes filtros."
      rowTone={(row) => (row.overdue ? "warning" : undefined)}
    />
  );
}
