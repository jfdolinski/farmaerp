"use client";

import { useActionState } from "react";
import { brl } from "../contas-a-pagar/format";
import { type ExpenseState, linkExpenseMail, resolveExpenseMail } from "../despesas/actions";
import { type ExpenseMailList, type ExpenseMailRow, monthText } from "../despesas/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";

/** Vincula a fatura sem despesa a uma despesa da mesma filial. */
export function LinkMailForm({ mail, expenses }: { mail: ExpenseMailRow; expenses: ExpenseMailList["expenses"] }) {
  const [state, action, pending] = useActionState<ExpenseState, FormData>(linkExpenseMail, {});
  const choices = expenses.filter((expense) => expense.branch_id === mail.branch_id);
  if (choices.length === 0) {
    return <p className={styles.hint}>Nenhuma despesa recente nesta filial: lance a despesa e volte para vincular.</p>;
  }
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="id" value={mail.id} />
      <label>
        Despesa desta fatura
        <select name="expense" required defaultValue="">
          <option value="" disabled>
            Escolha
          </option>
          {choices.map((expense) => (
            <option key={expense.id} value={expense.id}>
              {monthText(expense.month)} · {expense.type_name}: {expense.supplier_name}
              {expense.description ? ` (${expense.description})` : ""} · {brl(expense.amount)}
            </option>
          ))}
        </select>
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Vinculando..." : "Vincular"}
      </button>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}

/** Marca o aviso como conferido: a fatura e os anexos continuam guardados. */
export function ResolveMailForm({ mail }: { mail: ExpenseMailRow }) {
  const [state, action, pending] = useActionState<ExpenseState, FormData>(resolveExpenseMail, {});
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="id" value={mail.id} />
      <button type="submit" disabled={pending}>
        {pending ? "Gravando..." : mail.outcome === "unlinked" ? "Não é despesa: tirar da lista" : "Marcar como conferida"}
      </button>
      {state.error && <ErrorNotice error={state.error} />}
    </form>
  );
}
