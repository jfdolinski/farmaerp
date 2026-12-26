"use client";

import { useActionState, useMemo, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { formatDecimalOnBlur, MONEY } from "../shell/decimal-field";
import { addDebit, changeDueDate, CreditState, renegotiate } from "./actions";
import styles from "../terminais/page.module.css";
import { ReasonInput } from "../shell/reason-input";

export interface OpenInstallment {
  id: string;
  sale_id: string;
  sale_code: string;
  source?: "sale" | "legacy" | "renegotiation" | "debit";
  legacy?: boolean;
  operation_reason?: string | null;
  branch_name: string;
  dependent_name: string | null;
  number: number;
  count: number;
  due_date: string;
  amount: number;
  position: { fee: number; interest: number; principal: number };
}

const brl = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const moneyText = (value: number) => value.toLocaleString("pt-BR", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const dayText = (value: string) => value.split("-").reverse().join("/");
const cents = (value: number) => Math.round(value * 100);

/** Lê "1.234,56" ou "1234.56"; NaN quando não é número. */
function parseMoney(raw: string): number {
  const text = raw.trim();
  const value = text.includes(",") ? text.replaceAll(".", "").replace(",", ".") : text;
  return value === "" ? Number.NaN : Number(value);
}

/** Soma meses a uma data AAAA-MM-DD; o dia que não existe no mês vai para o último dia dele. */
export function addMonths(day: string, months: number): string {
  const [year, month, date] = day.split("-").map(Number);
  const total = year * 12 + (month - 1) + months;
  const last = new Date(Date.UTC(Math.floor(total / 12), (total % 12) + 1, 0)).getUTCDate();
  const target = new Date(Date.UTC(Math.floor(total / 12), total % 12, Math.min(date, last)));
  return target.toISOString().slice(0, 10);
}

function addDays(day: string, days: number): string {
  return new Date(Date.parse(`${day}T00:00:00Z`) + days * 86400000).toISOString().slice(0, 10);
}

/** Parcelas novas: o total dividido em [count], o centavo que sobra na primeira, uma por mês. */
export function renegotiationPlan(totalCents: number, count: number, firstDue: string) {
  const base = Math.floor(totalCents / count);
  return Array.from({ length: count }, (_, i) => ({
    dueDate: addMonths(firstDue, i),
    amount: moneyText((base + (i === 0 ? totalCents - base * count : 0)) / 100),
  }));
}

const totalToday = (item: OpenInstallment) => item.position.fee + item.position.interest + item.position.principal;

function Done({ state, text }: { state: CreditState; text: string }) {
  return (
    <>
      {state.done && <p className={styles.success}>{text}</p>}
      <ErrorNotice error={state.error} />
    </>
  );
}

/** Novo vencimento de uma parcela, com o motivo. */
function DueDateForm({ item, customerId, today }: { item: OpenInstallment; customerId: string; today: string }) {
  const [state, action, pending] = useActionState<CreditState, FormData>(changeDueDate, {});
  return (
    <details className={styles.reason}>
      <summary>Alterar vencimento</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="installmentId" value={item.id} />
        <input type="hidden" name="back" value={`/clientes/${customerId}`} />
        <label>
          Novo vencimento
          <input name="dueDate" type="date" required min={today} max={addDays(today, 1826)} defaultValue={item.due_date < today ? today : item.due_date} />
        </label>
        <label>
          Motivo
          <ReasonInput place="credit.due_date" required />
        </label>
        <button type="submit" disabled={pending}>
          Salvar vencimento
        </button>
        <p className={styles.hint}>Multa e juros passam a contar do novo vencimento.</p>
        <Done state={state} text="Vencimento alterado." />
      </form>
    </details>
  );
}

/** Prévia do reparcelamento: total de hoje (editável), quantidade e primeiro vencimento; as parcelas podem ser ajustadas. */
function RenegotiationForm({
  accountId,
  customerId,
  today,
  chosen,
  onDone,
}: {
  accountId: string;
  customerId: string;
  today: string;
  chosen: OpenInstallment[];
  onDone: () => void;
}) {
  const [state, action, pending] = useActionState<CreditState, FormData>(async (previous: CreditState, form: FormData) => {
    const result = await renegotiate(previous, form);
    if (result.done) onDone();
    return result;
  }, {});
  const original = chosen.reduce((sum, item) => sum + cents(totalToday(item)), 0);
  const charges = chosen.reduce((sum, item) => sum + cents(item.position.fee + item.position.interest), 0);
  const [total, setTotal] = useState(moneyText(original / 100));
  const [count, setCount] = useState(1);
  const [firstDue, setFirstDue] = useState(addMonths(today, 1));
  const [plan, setPlan] = useState(() => renegotiationPlan(original, 1, addMonths(today, 1)));
  const rebuild = (nextTotal: string, nextCount: number, nextFirst: string) => {
    const value = parseMoney(nextTotal);
    if (Number.isFinite(value) && value > 0 && nextCount >= 1 && nextCount <= 24 && nextFirst) {
      setPlan(renegotiationPlan(cents(value), nextCount, nextFirst));
    }
  };
  const planCents = plan.reduce((sum, item) => sum + cents(parseMoney(item.amount) || 0), 0);
  const payload = useMemo(
    () => JSON.stringify({ installmentIds: chosen.map((item) => item.id), expectedTotal: original / 100, installments: plan }),
    [chosen, original, plan],
  );
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="accountId" value={accountId} />
      <input type="hidden" name="back" value={`/clientes/${customerId}`} />
      <input type="hidden" name="plan" value={payload} />
      <p>
        {chosen.length} {chosen.length === 1 ? "parcela escolhida" : "parcelas escolhidas"}: {brl(original / 100)} hoje
        {charges > 0 && <> (com {brl(charges / 100)} de multa e juros)</>}.
      </p>
      <div className={styles.inline}>
        <label>
          Total reparcelado (R$)
          <input
            inputMode="decimal"
            value={total}
            onChange={(event) => setTotal(event.target.value)}
            onBlur={(event) => {
              formatDecimalOnBlur(MONEY)(event);
              setTotal(event.target.value);
              rebuild(event.target.value, count, firstDue);
            }}
          />
        </label>
        <label>
          Parcelas
          <input
            type="number"
            min={1}
            max={24}
            value={count}
            onChange={(event) => {
              const next = Number(event.target.value);
              setCount(next);
              rebuild(total, next, firstDue);
            }}
          />
        </label>
        <label>
          Primeiro vencimento
          <input
            type="date"
            min={today}
            value={firstDue}
            onChange={(event) => {
              setFirstDue(event.target.value);
              rebuild(total, count, event.target.value);
            }}
          />
        </label>
      </div>
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Parcela nova</th>
              <th>Vencimento</th>
              <th>Valor (R$)</th>
            </tr>
          </thead>
          <tbody>
            {plan.map((item, index) => (
              <tr key={index}>
                <td>
                  {index + 1} de {plan.length}
                </td>
                <td>
                  <input
                    type="date"
                    min={today}
                    value={item.dueDate}
                    onChange={(event) => setPlan(plan.map((row, i) => (i === index ? { ...row, dueDate: event.target.value } : row)))}
                  />
                </td>
                <td>
                  <input
                    inputMode="decimal"
                    value={item.amount}
                    onBlur={formatDecimalOnBlur(MONEY)}
                    onChange={(event) => setPlan(plan.map((row, i) => (i === index ? { ...row, amount: event.target.value } : row)))}
                  />
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <p className={planCents === original ? styles.hint : styles.warning}>
        Soma das parcelas novas: {brl(planCents / 100)}
        {planCents !== original && <> ({planCents > original ? "acima" : "abaixo"} do total de hoje em {brl(Math.abs(planCents - original) / 100)})</>}.
        As parcelas escolhidas ficam marcadas como reparceladas.
      </p>
      <div className={styles.inline}>
        <label>
          Motivo
          <ReasonInput place="credit.renegotiate" required />
        </label>
        <button type="submit" disabled={pending}>
          Reparcelar
        </button>
      </div>
      <Done state={state} text="Reparcelado." />
    </form>
  );
}

/** Débito avulso: valor, vencimento e motivo. */
export function DebitForm({ accountId, customerId, today }: { accountId: string; customerId: string; today: string }) {
  const [state, action, pending] = useActionState<CreditState, FormData>(addDebit, {});
  return (
    <details className={styles.reason}>
      <summary>Lançar débito</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="accountId" value={accountId} />
        <input type="hidden" name="back" value={`/clientes/${customerId}`} />
        <label>
          Valor (R$)
          <input name="amount" inputMode="decimal" required onBlur={formatDecimalOnBlur(MONEY)} />
        </label>
        <label>
          Vencimento
          <input name="dueDate" type="date" required min={today} max={addDays(today, 1826)} defaultValue={addMonths(today, 1)} />
        </label>
        <label>
          Motivo
          <ReasonInput place="credit.debit" required />
        </label>
        <button type="submit" disabled={pending}>
          Lançar débito
        </button>
        <p className={styles.hint}>Vira uma parcela nova no crediário do cliente, recebida no caixa como as outras.</p>
        <Done state={state} text="Débito lançado." />
      </form>
    </details>
  );
}

/**
 * Parcelas em aberto da conta, com as ações de quem pode: alterar o vencimento de cada parcela e
 * marcar parcelas para reparcelar (com a prévia das parcelas novas antes de confirmar).
 */
export function OpenInstallments({
  accountId,
  customerId,
  today,
  items,
  canChangeDue,
  canRenegotiate,
}: {
  accountId: string;
  customerId: string;
  today: string;
  items: OpenInstallment[];
  canChangeDue: boolean;
  canRenegotiate: boolean;
}) {
  const [checked, setChecked] = useState<Set<string>>(new Set());
  const [renegotiating, setRenegotiating] = useState(false);
  const chosen = items.filter((item) => checked.has(item.id));
  const toggle = (id: string) =>
    setChecked((current) => {
      const next = new Set(current);
      if (!next.delete(id)) next.add(id);
      return next;
    });
  if (items.length === 0) return <p className={styles.hint}>Nada em aberto.</p>;
  return (
    <>
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              {canRenegotiate && (
                <th>
                  <input
                    type="checkbox"
                    aria-label="Marcar todas"
                    checked={checked.size === items.length}
                    onChange={() => setChecked(checked.size === items.length ? new Set() : new Set(items.map((item) => item.id)))}
                  />
                </th>
              )}
              <th>Vencimento</th>
              <th>Compra</th>
              <th>Parcela</th>
              <th>Valor</th>
              <th>Em aberto</th>
              <th>Multa e juros hoje</th>
              {canChangeDue && <th>Ações</th>}
            </tr>
          </thead>
          <tbody>
            {items.map((item) => (
              <tr key={item.id}>
                {canRenegotiate && (
                  <td>
                    <input type="checkbox" aria-label="Marcar parcela" checked={checked.has(item.id)} onChange={() => toggle(item.id)} />
                  </td>
                )}
                <td>{dayText(item.due_date)}</td>
                <td>
                  {(item.source ?? (item.legacy ? "legacy" : "sale")) === "sale" ? (
                    <a href={`/vendas/${item.sale_id}`}>{item.sale_code}</a>
                  ) : (
                    <span title={item.operation_reason ?? "Venda do sistema anterior"}>{item.sale_code}</span>
                  )}
                  <small className={styles.hint}>
                    {" "}
                    · {item.branch_name}
                    {item.dependent_name ? ` · ${item.dependent_name}` : ""}
                    {item.operation_reason ? ` · ${item.operation_reason}` : ""}
                  </small>
                </td>
                <td>
                  {item.number} de {item.count}
                </td>
                <td>{brl(item.amount)}</td>
                <td>{brl(item.position.principal)}</td>
                <td>{item.position.fee + item.position.interest > 0 ? brl(item.position.fee + item.position.interest) : "—"}</td>
                {canChangeDue && (
                  <td>
                    <DueDateForm item={item} customerId={customerId} today={today} />
                  </td>
                )}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {canRenegotiate && (
        <div className={styles.inline}>
          <button type="button" disabled={chosen.length === 0} onClick={() => setRenegotiating(!renegotiating)}>
            {renegotiating ? "Fechar reparcelamento" : `Reparcelar ${chosen.length === 0 ? "" : `(${chosen.length})`}`}
          </button>
          {chosen.length === 0 && <span className={styles.hint}>Marque as parcelas que vão ser reparceladas.</span>}
        </div>
      )}
      {canRenegotiate && renegotiating && chosen.length > 0 && (
        <RenegotiationForm
          key={chosen.map((item) => item.id).join(",")}
          accountId={accountId}
          customerId={customerId}
          today={today}
          chosen={chosen}
          onDone={() => {
            setChecked(new Set());
            setRenegotiating(false);
          }}
        />
      )}
    </>
  );
}
