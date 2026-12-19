"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { adjustTitle, type PayableState, payTitle, reversePayment } from "./actions";
import { adjustmentsText, brl, dateText, METHOD_LABELS, PayablePayment, PayableRow } from "./format";
import { formatDecimalOnBlur, MONEY } from "../shell/decimal-field";

/** Baixa do título: já vem com o saldo (do valor a pagar) e a data de hoje. */
export function PayForm({ row, today }: { row: PayableRow; today: string }) {
  const [state, action, pending] = useActionState<PayableState, FormData>(payTitle, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={row.id} />
      <div className={styles.inline}>
        <label>
          Pago em
          <input type="date" name="paidOn" defaultValue={today} max={today} required />
        </label>
        <label>
          Valor do título pago
          <input name="principal" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} defaultValue={row.balance.toFixed(2).replace(".", ",")} required size={10} />
        </label>
        <label>
          Juros/multa
          <input name="interest" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} placeholder="0,00" size={8} />
        </label>
        <label>
          Desconto na baixa
          <input name="discount" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} placeholder="0,00" size={8} />
        </label>
        <label>
          Forma
          <select name="method" defaultValue="boleto">
            {Object.entries(METHOD_LABELS).map(([value, label]) => (
              <option key={value} value={value}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <label>
          Observação (opcional)
          <input name="note" maxLength={300} size={24} />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Registrando..." : "Dar baixa"}
        </button>
      </div>
      <p className={styles.hint}>
        Baixa parcial deixa o saldo em aberto. O valor pago é o valor do título mais os juros, menos o desconto na baixa. Desconto,
        acréscimo e taxa de boleto do próprio título ficam em Ajustar, antes da primeira baixa.
      </p>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}

function ReverseForm({ payment }: { payment: PayablePayment }) {
  const [open, setOpen] = useState(false);
  const [state, action, pending] = useActionState<PayableState, FormData>(reversePayment, {});
  if (!open) {
    return (
      <button type="button" onClick={() => setOpen(true)}>
        Estornar
      </button>
    );
  }
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="id" value={payment.id} />
      <label>
        Motivo do estorno
        <input name="reason" required minLength={5} maxLength={300} size={30} />
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Estornando..." : "Confirmar estorno"}
      </button>
      <button type="button" onClick={() => setOpen(false)}>
        Cancelar
      </button>
      {state.error && <ErrorNotice error={state.error} />}
    </form>
  );
}

/** Baixas do título, com o estorno para quem pode. */
export function PaymentList({ row }: { row: PayableRow }) {
  if (row.payments.length === 0) return <p className={styles.hint}>Nenhuma baixa ainda.</p>;
  return (
    <ul className={styles.bullets}>
      {row.payments.map((payment) => (
        <li key={payment.id}>
          <span className={payment.reversed_at ? styles.hint : undefined}>
            {dateText(payment.paid_on)}: {brl(payment.paid_amount)} ({METHOD_LABELS[payment.method] ?? payment.method}) — título{" "}
            {brl(payment.principal)}
            {payment.interest > 0 && `, juros ${brl(payment.interest)}`}
            {payment.discount > 0 && `, desconto ${brl(payment.discount)}`}, por {payment.paid_by_name}
            {payment.note && `. ${payment.note}`}
          </span>
          {payment.reversed_at ? (
            <small className={styles.warning}>
              {" "}
              Estornada por {payment.reversed_by_name}: {payment.reversal_reason}
            </small>
          ) : (
            row.can_pay && <ReverseForm payment={payment} />
          )}
        </li>
      ))}
    </ul>
  );
}

const amountInput = (value: number) => (value > 0 ? value.toFixed(2).replace(".", ",") : "");

/** Desconto, acréscimo e taxa de boleto do título, enquanto ele não tem baixa; o motivo é opcional. */
export function AdjustForm({ row }: { row: PayableRow }) {
  const [state, action, pending] = useActionState<PayableState, FormData>(adjustTitle, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={row.id} />
      <div className={styles.inline}>
        <label>
          Desconto
          <input name="discount" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} placeholder="0,00" size={8} defaultValue={amountInput(row.discount)} />
        </label>
        <label>
          Acréscimo
          <input name="surcharge" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} placeholder="0,00" size={8} defaultValue={amountInput(row.surcharge)} />
        </label>
        <label>
          Taxa de boleto
          <input name="bankFee" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} placeholder="0,00" size={8} defaultValue={amountInput(row.bank_fee)} />
        </label>
        <label>
          Motivo (opcional)
          <input name="reason" maxLength={300} size={24} />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Gravando..." : "Gravar ajuste"}
        </button>
      </div>
      <p className={styles.hint}>
        A pagar = valor do título ({brl(row.amount)}) − desconto + acréscimo + taxa de boleto. Depois da primeira baixa o título não muda mais.
      </p>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}

/** Quem mudou desconto, acréscimo e taxa do título, quando e por quê. */
export function AdjustmentList({ row }: { row: PayableRow }) {
  if (row.adjustments.length === 0) return null;
  return (
    <ul className={styles.bullets}>
      {row.adjustments.map((item) => {
        const before = adjustmentsText({ discount: item.previous_discount, surcharge: item.previous_surcharge, bank_fee: item.previous_bank_fee });
        const after = adjustmentsText(item);
        return (
          <li key={item.id}>
            {new Date(item.created_at).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" })}, {item.user_name}: {before || "sem ajuste"} → {after || "sem ajuste"}
            {item.reason && `. ${item.reason}`}
          </li>
        );
      })}
    </ul>
  );
}

/** Quem mudou vencimento, número ou valor do título na planilha, quando e por quê. */
export function EditList({ row }: { row: PayableRow }) {
  if (row.edits.length === 0) return null;
  return (
    <ul className={styles.bullets}>
      {row.edits.map((item) => {
        const changes = [
          item.previous_due_date !== item.due_date && `vencimento ${dateText(item.previous_due_date)} → ${dateText(item.due_date)}`,
          item.previous_number !== item.number && `número ${item.previous_number ?? "sem número"} → ${item.number ?? "sem número"}`,
          item.previous_amount !== item.amount && `valor ${brl(item.previous_amount)} → ${brl(item.amount)}`,
        ].filter(Boolean);
        return (
          <li key={item.id}>
            {new Date(item.created_at).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" })}, {item.user_name}: {changes.join("; ")}
            {item.reason && `. ${item.reason}`}
          </li>
        );
      })}
    </ul>
  );
}
