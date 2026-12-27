"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { cancelExpense, confirmExpenseAmount, type ExpenseState, saveExpenseTaxes } from "./actions";
import {
  canCredit, centsInput, centsText, type ExpenseRow, type ExpenseTax, TAX_KINDS, TAX_LABELS, taxCents,
  type TaxKind, toCentsOrZero, toRate,
} from "./format";
import { type DecimalPlaces, formatDecimalOnBlur, formatDecimalText, MONEY, PERCENT } from "../shell/decimal-field";
import { ReasonInput } from "../shell/reason-input";

/** Cancelamento com motivo (só aparece sem parcela paga). */
export function CancelExpenseForm({ row }: { row: ExpenseRow }) {
  const [open, setOpen] = useState(false);
  const [state, action, pending] = useActionState<ExpenseState, FormData>(cancelExpense, {});
  if (!open) {
    return (
      <button type="button" onClick={() => setOpen(true)}>
        Cancelar despesa
      </button>
    );
  }
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="id" value={row.id} />
      <label>
        Motivo do cancelamento
        <ReasonInput place="expense.cancel" required size={30} />
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Cancelando..." : "Confirmar cancelamento"}
      </button>
      <button type="button" onClick={() => setOpen(false)}>
        Voltar
      </button>
      {state.error && <ErrorNotice error={state.error} />}
    </form>
  );
}

/** Confirma ou ajusta o valor (e o vencimento) da despesa programada, enquanto não há baixa. */
export function ConfirmAmountForm({ row }: { row: ExpenseRow }) {
  const [state, action, pending] = useActionState<ExpenseState, FormData>(confirmExpenseAmount, {});
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="id" value={row.id} />
      <label>
        Valor da fatura
        <input name="amount" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} required size={10} defaultValue={row.amount.toFixed(2).replace(".", ",")} />
      </label>
      <label>
        Vencimento
        <input type="date" name="dueDate" defaultValue={row.titles[0]?.due_date ?? ""} />
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Gravando..." : row.amount_pending ? "Confirmar valor" : "Ajustar valor"}
      </button>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}

interface TaxDraft {
  base: string;
  rate: string;
  amount: string;
  creditable: boolean;
}

const draftOf = (tax?: ExpenseTax): TaxDraft => ({
  base: tax?.base === null || tax?.base === undefined ? "" : tax.base.toFixed(2).replace(".", ","),
  rate: tax?.rate === null || tax?.rate === undefined ? "" : String(tax.rate).replace(".", ","),
  amount: tax ? tax.amount.toFixed(2).replace(".", ",") : "",
  creditable: tax?.creditable ?? false,
});

/**
 * Impostos da despesa, um por linha. Com a base e a alíquota, o valor é calculado (e pode ser
 * corrigido). Só entra o imposto com valor. O resultado vai no campo escondido "taxes".
 */
export function TaxFields({ taxes = [] }: { taxes?: ExpenseTax[] }) {
  const [drafts, setDrafts] = useState<Record<TaxKind, TaxDraft>>(
    () => Object.fromEntries(TAX_KINDS.map((kind) => [kind, draftOf(taxes.find((tax) => tax.kind === kind))])) as Record<TaxKind, TaxDraft>,
  );
  const change = (kind: TaxKind, field: "base" | "rate" | "amount", value: string) => {
    const next = { ...drafts[kind], [field]: value };
    if (field !== "amount") {
      const base = toCentsOrZero(next.base);
      const rate = toRate(next.rate);
      if (base !== null && rate !== null) next.amount = centsInput(taxCents(base, rate));
    }
    setDrafts({ ...drafts, [kind]: next });
  };
  // Ao sair do campo: só o texto (o valor do imposto digitado à mão não é refeito).
  const formatTax = (kind: TaxKind, field: "base" | "rate" | "amount", places: DecimalPlaces) => {
    const text = formatDecimalText(drafts[kind][field], places);
    if (text !== drafts[kind][field]) setDrafts({ ...drafts, [kind]: { ...drafts[kind], [field]: text } });
  };
  const payload = TAX_KINDS.flatMap((kind) => {
    const draft = drafts[kind];
    if (draft.amount.trim() === "") return [];
    const amount = toCentsOrZero(draft.amount);
    const base = draft.base.trim() === "" ? null : toCentsOrZero(draft.base);
    const rate = draft.rate.trim() === "" ? null : toRate(draft.rate);
    return [{
      kind,
      // O que não deu para ler vai como foi digitado, e a API recusa com a mensagem certa.
      amount: amount === null ? draft.amount : centsText(amount),
      base: draft.base.trim() === "" ? null : base === null ? draft.base : centsText(base),
      rate: draft.rate.trim() === "" ? null : rate === null ? draft.rate : (rate / 10000).toFixed(4),
      creditable: canCredit(kind) && draft.creditable,
    }];
  });
  return (
    <div className={styles.tableWrap}>
      <table>
        <thead>
          <tr>
            <th>Imposto</th>
            <th>Base</th>
            <th>Alíquota (%)</th>
            <th>Valor</th>
            <th>Gera crédito</th>
          </tr>
        </thead>
        <tbody>
          {TAX_KINDS.map((kind) => (
            <tr key={kind}>
              <td>{TAX_LABELS[kind]}</td>
              <td>
                <input aria-label={`Base de ${TAX_LABELS[kind]}`} inputMode="decimal" size={10} placeholder="0,00" value={drafts[kind].base} onChange={(event) => change(kind, "base", event.target.value)} onBlur={() => formatTax(kind, "base", MONEY)} />
              </td>
              <td>
                <input aria-label={`Alíquota de ${TAX_LABELS[kind]}`} inputMode="decimal" size={6} placeholder="0" value={drafts[kind].rate} onChange={(event) => change(kind, "rate", event.target.value)} onBlur={() => formatTax(kind, "rate", PERCENT)} />
              </td>
              <td>
                <input aria-label={`Valor de ${TAX_LABELS[kind]}`} inputMode="decimal" size={10} placeholder="0,00" value={drafts[kind].amount} onChange={(event) => change(kind, "amount", event.target.value)} onBlur={() => formatTax(kind, "amount", MONEY)} />
              </td>
              <td>
                {canCredit(kind) ? (
                  <input
                    type="checkbox"
                    aria-label={`${TAX_LABELS[kind]} gera crédito`}
                    checked={drafts[kind].creditable}
                    onChange={(event) => setDrafts({ ...drafts, [kind]: { ...drafts[kind], creditable: event.target.checked } })}
                  />
                ) : (
                  <small className={styles.hint}>retenção</small>
                )}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
      <input type="hidden" name="taxes" value={JSON.stringify(payload)} />
    </div>
  );
}

/** Informa ou corrige os impostos de uma despesa já lançada. */
export function TaxesForm({ row }: { row: ExpenseRow }) {
  const [state, action, pending] = useActionState<ExpenseState, FormData>(saveExpenseTaxes, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={row.id} />
      <TaxFields taxes={row.taxes} />
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Gravando..." : "Gravar impostos"}
        </button>
      </div>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}
