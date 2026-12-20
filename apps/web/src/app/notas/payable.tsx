"use client";

import { useActionState, useMemo, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { dateText, dayText, moneyText } from "./format";
import { confirmPayable, PayableState } from "./payable-actions";
import { formatDecimalText, MONEY } from "../shell/decimal-field";

interface Title {
  number: string | null;
  due_date: string;
  amount: number;
  /** Desconto, acréscimo e taxa de boleto do título (nos confirmados); a pagar = valor − desconto + acréscimo + taxa. */
  discount?: number;
  surcharge?: number;
  bank_fee?: number;
  amount_due?: number;
}

export interface Payable {
  /** O que a nota gera de financeiro: o total menos os itens de operação sem contas a pagar. */
  invoice_total: number;
  note_total: number;
  excluded_total: number;
  /** Nenhum item gera contas a pagar: a nota é lançada sem título. */
  no_finance: boolean;
  source: "xml" | "suggested";
  content_pending: boolean;
  suggestion: Title[];
  /** Títulos com baixa de uma entrada excluída desta nota: voltam como estão e entram na confirmação. */
  recovered?: (Title & { line: number; paid: number; status: string })[];
  recovered_total?: number;
  items: PayableItem[];
  can_confirm: boolean;
  confirmed: null | {
    confirmed_at: string;
    confirmed_by: string;
    edited: boolean;
    payable_total: number;
    invoice_total: number;
    difference: number;
    titles: (Title & {
      line: number;
      status: string;
      recovered?: boolean;
      /** Boleto em que o título foi mesclado com os de outras notas. */
      merged_into?: { number: string | null; due_date: string; amount_due: number; status: string } | null;
    })[];
    apportionment: { item_number: number; description: string; value: number; adjustment: number }[];
  };
}

export interface PayableItem {
  item_number: number;
  description: string;
  value: number;
}

const FIELD_LABELS = { discount: "Desconto", surcharge: "Acréscimo", fee: "Taxa de boleto" } as const;
const STATUS_TEXT: Record<string, string> = { open: "Em aberto", partial: "Parcial", paid: "Pago" };

const SOURCE_TEXT: Record<Payable["source"], string> = {
  xml: "Títulos das duplicatas do XML da nota.",
  suggested: "O XML não traz duplicatas: a sugestão é um título com o valor da nota, vencendo na emissão. Confira com o boleto.",
};

/** Número digitado (1.234,56 ou 1234.56); null se inválido. */
function parseAmount(raw: string): number | null {
  const text = raw.trim();
  const normalized = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  return /^\d{1,13}(\.\d{1,2})?$/.test(normalized) ? Number(normalized) : null;
}
const cents = (value: number) => Math.round(value * 100);
const amountInput = (value: number) => value.toFixed(2).replace(".", ",");
/** Desconto, acréscimo ou taxa digitado: vazio vale 0; null se inválido. */
const optionalAmount = (raw: string) => (raw.trim() === "" ? 0 : parseAmount(raw));

type RowField = "number" | "due" | "amount" | "discount" | "surcharge" | "fee";
interface Row {
  key: number;
  number: string;
  due: string;
  amount: string;
  discount: string;
  surcharge: string;
  fee: string;
}
/** Valor a pagar do título digitado (valor − desconto + acréscimo + taxa); null se algo é inválido. */
function dueOf(row: Row): number | null {
  const values = [parseAmount(row.amount), optionalAmount(row.discount), optionalAmount(row.surcharge), optionalAmount(row.fee)];
  if (values.some((value) => value === null)) return null;
  const [amount, discount, surcharge, fee] = values.map((value) => cents(value ?? 0));
  return (amount - discount + surcharge + fee) / 100;
}

/** O mesmo rateio do banco: na proporção do valor de cada item; o último fica com a sobra. */
function apportion(items: PayableItem[], difference: number) {
  const base = items.reduce((sum, item) => sum + item.value, 0);
  let given = 0;
  return items.map((item, index) => {
    const share = base > 0 ? item.value / base : 0;
    const adjustment = index === items.length - 1 ? cents(difference) - given : Math.round(cents(difference) * share);
    given += adjustment;
    return { ...item, share: share * 100, adjustment: adjustment / 100 };
  });
}

/** Os títulos editáveis, o aviso da diferença e o rateio; confirmar grava os títulos e lança a nota. */
function PayableForm({ invoiceId, payable, items }: { invoiceId: string; payable: Payable; items: PayableItem[] }) {
  const [state, action, pending] = useActionState<PayableState, FormData>(confirmPayable, {});
  const [rows, setRows] = useState<Row[]>(() =>
    payable.suggestion.map((title, index) => ({
      key: index, number: title.number ?? "", due: title.due_date, amount: amountInput(title.amount), discount: "", surcharge: "", fee: "",
    })),
  );
  const [nextKey, setNextKey] = useState(rows.length);
  const recovered = payable.recovered ?? [];
  // Os recuperados já estão lançados: somam no total comparado com a nota.
  const recoveredTotal = payable.recovered_total ?? 0;
  const total = rows.reduce((sum, row) => sum + (parseAmount(row.amount) ?? 0), 0) + recoveredTotal;
  const totalDue =
    rows.reduce((sum, row) => sum + (dueOf(row) ?? 0), 0) + recovered.reduce((sum, title) => sum + (title.amount_due ?? title.amount), 0);
  const invalid = rows.some((row) => parseAmount(row.amount) === null || parseAmount(row.amount) === 0 || !row.due || (dueOf(row) ?? 0) <= 0);
  const adjusted = rows.some((row) => [row.discount, row.surcharge, row.fee].some((value) => value.trim() !== ""));
  const difference = (cents(total) - cents(payable.invoice_total)) / 100;
  const percent = payable.invoice_total > 0 ? (difference / payable.invoice_total) * 100 : 0;
  const shares = useMemo(() => apportion(items, difference), [items, difference]);
  const update = (key: number, field: RowField, value: string) =>
    setRows(rows.map((row) => (row.key === key ? { ...row, [field]: value } : row)));

  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={invoiceId} />
      {recovered.length > 0 && (
        <>
          <p className={styles.warning} role="status">
            {recovered.length === 1
              ? "Esta nota teve a entrada excluída com um título já baixado. Ele volta como está"
              : `Esta nota teve a entrada excluída com ${recovered.length} títulos já baixados. Eles voltam como estão`}{" "}
            ({moneyText(recoveredTotal)}) e entram no contas a pagar da nota: informe abaixo só o restante.
          </p>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Título</th>
                  <th>Número</th>
                  <th>Vencimento</th>
                  <th>Valor</th>
                  <th>Baixado</th>
                  <th>Situação</th>
                </tr>
              </thead>
              <tbody>
                {recovered.map((title) => (
                  <tr key={title.line}>
                    <td>{title.line}</td>
                    <td>{title.number ?? ""}</td>
                    <td>{dayText(title.due_date)}</td>
                    <td>{moneyText(title.amount)}</td>
                    <td>{moneyText(title.paid)}</td>
                    <td>{STATUS_TEXT[title.status] ?? title.status}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </>
      )}
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Título</th>
              <th>Número</th>
              <th>Vencimento</th>
              <th>Valor</th>
              <th>Desconto</th>
              <th>Acréscimo</th>
              <th>Taxa de boleto</th>
              <th>A pagar</th>
              <th />
            </tr>
          </thead>
          <tbody>
            {rows.map((row, index) => (
              <tr key={row.key}>
                <td>{index + 1}</td>
                <td>
                  <input name={`number-${row.key}`} value={row.number} maxLength={60} size={10} onChange={(e) => update(row.key, "number", e.target.value)} />
                </td>
                <td>
                  <input name={`due-${row.key}`} type="date" required value={row.due} onChange={(e) => update(row.key, "due", e.target.value)} />
                </td>
                <td>
                  <input
                    name={`amount-${row.key}`}
                    required
                    inputMode="decimal"
                    size={10}
                    value={row.amount}
                    aria-label={`Valor do título ${index + 1}`}
                    onChange={(e) => update(row.key, "amount", e.target.value)}
                    onBlur={() => update(row.key, "amount", formatDecimalText(row.amount, MONEY))}
                  />
                </td>
                {(["discount", "surcharge", "fee"] as const).map((field) => (
                  <td key={field}>
                    <input
                      name={`${field}-${row.key}`}
                      inputMode="decimal"
                      size={7}
                      placeholder="0,00"
                      value={row[field]}
                      aria-label={`${FIELD_LABELS[field]} do título ${index + 1}`}
                      onChange={(e) => update(row.key, field, e.target.value)}
                      onBlur={() => update(row.key, field, formatDecimalText(row[field], MONEY))}
                    />
                  </td>
                ))}
                <td>{dueOf(row) === null ? "—" : moneyText(dueOf(row) ?? 0)}</td>
                <td>
                  {(rows.length > 1 || recovered.length > 0) && (
                    <button type="button" onClick={() => setRows(rows.filter((other) => other.key !== row.key))}>
                      Tirar
                    </button>
                  )}
                </td>
              </tr>
            ))}
          </tbody>
          <tfoot>
            <tr>
              <th colSpan={3}>Total dos títulos{recovered.length > 0 && " (com os já baixados)"}</th>
              <th>{moneyText(total)}</th>
              <th colSpan={3} />
              <th>{moneyText(totalDue)}</th>
              <th />
            </tr>
          </tfoot>
        </table>
      </div>
      <div>
        <button
          type="button"
          onClick={() => {
            setRows([...rows, { key: nextKey, number: "", due: rows.at(-1)?.due ?? "", amount: "", discount: "", surcharge: "", fee: "" }]);
            setNextKey(nextKey + 1);
          }}
        >
          Acrescentar título
        </button>
      </div>

      {adjusted && (
        <p className={styles.hint}>
          Desconto, acréscimo e taxa de boleto mudam só o valor a pagar de cada título: não entram na comparação com a nota nem no custo
          dos produtos. Podem ser ajustados no Contas a pagar enquanto o título não tem baixa.
        </p>
      )}
      {difference === 0 ? (
        <p className={styles.success}>O total dos títulos bate com o valor da nota ({moneyText(payable.invoice_total)}).</p>
      ) : (
        <div className={styles.warning} role="status">
          <strong>
            O total dos títulos está {moneyText(Math.abs(difference))} {difference > 0 ? "acima" : "abaixo"} do valor da nota (
            {moneyText(payable.invoice_total)}): {difference > 0 ? "+" : "−"}
            {Math.abs(percent).toLocaleString("pt-BR", { maximumFractionDigits: 2 })}%.
          </strong>
          <span>A diferença será rateada pelos produtos, na proporção do valor de cada um na nota, e entra no custo de entrada.</span>
        </div>
      )}
      {difference !== 0 && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Item</th>
                <th>Produto</th>
                <th>Valor na nota</th>
                <th>Parte da nota</th>
                <th>Entra no custo</th>
              </tr>
            </thead>
            <tbody>
              {shares.map((row) => (
                <tr key={row.item_number}>
                  <td>{row.item_number}</td>
                  <td>{row.description}</td>
                  <td>{moneyText(row.value)}</td>
                  <td>{row.share.toLocaleString("pt-BR", { maximumFractionDigits: 2 })}%</td>
                  <td>
                    {row.adjustment > 0 ? "+" : ""}
                    {moneyText(row.adjustment)}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      <div>
        <button type="submit" disabled={pending || invalid || (rows.length === 0 && recovered.length === 0)}>
          {pending ? "Lançando..." : "Confirmar o contas a pagar e lançar a nota"}
        </button>
      </div>
      {state.done && <p className={styles.success}>Contas a pagar confirmado e nota lançada no estoque.</p>}
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Nota em que nenhum item gera contas a pagar: confirma sem título e lança. */
function NoFinanceForm({ invoiceId }: { invoiceId: string }) {
  const [state, action, pending] = useActionState<PayableState, FormData>(confirmPayable, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={invoiceId} />
      <div>
        <button type="submit" disabled={pending}>
          {pending ? "Lançando..." : "Lançar a nota sem contas a pagar"}
        </button>
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

export function PayableSection({
  invoiceId,
  payable,
  checkedIn,
}: {
  invoiceId: string;
  payable: Payable;
  checkedIn: boolean;
}) {
  const confirmed = payable.confirmed;
  return (
    <section className={styles.card}>
      <h2>Contas a pagar</h2>
      {payable.no_finance ? (
        <p className={styles.hint}>
          Pela operação dos itens (aba Itens), esta nota não gera contas a pagar: ela é lançada sem título.
        </p>
      ) : (
        <p className={styles.hint}>
          <strong>Fonte:</strong> {SOURCE_TEXT[payable.source]}
          {payable.content_pending && " O XML ainda está sendo lido: se ele trouxer duplicatas, a sugestão muda em instantes."}
        </p>
      )}
      {!payable.no_finance && payable.excluded_total > 0 && (
        <p className={styles.warning}>
          {moneyText(payable.excluded_total)} da nota ({moneyText(payable.note_total)}) são de itens cuja operação não gera
          contas a pagar. Os títulos devem somar {moneyText(payable.invoice_total)}.
        </p>
      )}
      {confirmed && (
        <>
          <p className={styles.success}>
            Confirmado por {confirmed.confirmed_by} em {dateText(confirmed.confirmed_at)}: {moneyText(confirmed.payable_total)}
            {confirmed.difference !== 0 &&
              ` (${moneyText(Math.abs(confirmed.difference))} ${confirmed.difference > 0 ? "acima" : "abaixo"} da nota, rateado no custo)`}
            {confirmed.edited ? "; os títulos foram ajustados à mão." : "."}
          </p>
          {confirmed.titles.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Título</th>
                  <th>Número</th>
                  <th>Vencimento</th>
                  <th>Valor</th>
                  <th>A pagar</th>
                  <th>Situação</th>
                </tr>
              </thead>
              <tbody>
                {confirmed.titles.map((title) => (
                  <tr key={title.line}>
                    <td>{title.line}</td>
                    <td>{title.number ?? ""}</td>
                    <td>{dayText(title.due_date)}</td>
                    <td>{moneyText(title.amount)}</td>
                    <td>{moneyText(title.amount_due ?? title.amount)}</td>
                    <td>
                      {STATUS_TEXT[title.status] ?? title.status}
                      {title.recovered && <small className={styles.hint}>Recuperado de uma entrada excluída</small>}
                      {title.merged_into && (
                        <small className={styles.hint}>
                          {" "}
                          Mesclado no boleto {title.merged_into.number ?? ""} de {moneyText(title.merged_into.amount_due)}, vencimento {dayText(title.merged_into.due_date)}
                        </small>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          )}
        </>
      )}
      {!confirmed && !checkedIn && <p className={styles.warning}>Faça a conferência (check-in) antes do contas a pagar.</p>}
      {!confirmed && checkedIn && !payable.can_confirm && (
        <p className={styles.hint}>Você não tem permissão para lançar notas nesta filial.</p>
      )}
      {payable.can_confirm && payable.no_finance && <NoFinanceForm invoiceId={invoiceId} />}
      {payable.can_confirm && !payable.no_finance && <PayableForm invoiceId={invoiceId} payable={payable} items={payable.items} />}
    </section>
  );
}
