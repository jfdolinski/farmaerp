"use client";

import { useActionState, useMemo, useState } from "react";
import { CopyCode } from "../contas-a-pagar/copy-code";
import { mismatchText, type PaymentCode, shortLine } from "../contas-a-pagar/payment-code";
import { PaymentCodeField } from "../contas-a-pagar/payment-code-field";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { dateText, dayText, moneyText } from "./format";
import { confirmPayable, PayableState } from "./payable-actions";
import { formatDecimalText, MONEY } from "../shell/decimal-field";
import { type Agreement, checkTitles, feeText, optionText, type PaymentOption } from "../fornecedores/terms";

interface Title {
  number: string | null;
  due_date: string;
  amount: number;
  /** Desconto, acréscimo e taxa de boleto do título (nos confirmados); a pagar = valor − desconto + acréscimo + taxa. */
  discount?: number;
  surcharge?: number;
  bank_fee?: number;
  amount_due?: number;
  /** Combinado com o fornecedor no dia do lançamento (nos confirmados). */
  agreed_due_date?: string | null;
  agreed_bank_fee?: number | null;
  /** Linha digitável do boleto (nos confirmados). */
  barcode?: string | null;
}

export interface Payable {
  /** O que a nota gera de financeiro: o total menos os itens de operação sem contas a pagar. */
  invoice_total: number;
  note_total: number;
  excluded_total: number;
  /** Nenhum item gera contas a pagar: a nota é lançada sem título. */
  no_finance: boolean;
  source: "xml" | "terms" | "suggested";
  content_pending: boolean;
  suggestion: Title[];
  /** O combinado com o fornecedor, enquanto a nota não foi confirmada. */
  agreement?: Agreement | null;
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
    /** A forma comparada, a taxa e quantos títulos vieram; vazio sem combinado. */
    agreed_terms?: (Partial<Pick<PaymentOption, "method" | "days" | "discount_percent">> & { bank_fee?: number; titles: number; branch_exception: boolean }) | null;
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
  terms: "O XML não traz duplicatas: as parcelas são as combinadas com o fornecedor (Fornecedor › Financeiro). Confira com o boleto.",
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

type RowField = "number" | "due" | "amount" | "discount" | "surcharge" | "fee" | "code";
interface Row {
  key: number;
  number: string;
  due: string;
  amount: string;
  discount: string;
  surcharge: string;
  fee: string;
  /** Código de barras do boleto, opcional, e o que ele traz depois de lido. */
  code: string;
  read: PaymentCode | null;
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
      key: index, number: title.number ?? "", due: title.due_date, amount: amountInput(title.amount), discount: "", surcharge: "",
      fee: title.bank_fee ? amountInput(title.bank_fee) : "", code: "", read: null,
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
  // O combinado com o fornecedor: só avisa, não impede de lançar.
  const checked = payable.agreement
    ? checkTitles(payable.agreement, rows.map((row) => ({ due: row.due, fee: optionalAmount(row.fee) ?? 0 })))
    : null;
  const outside = checked !== null && (checked.count !== null || checked.titles.some((title) => title.due !== null || title.fee !== null));
  const shares = useMemo(() => apportion(items, difference), [items, difference]);
  const update = (key: number, field: RowField, value: string) =>
    setRows((current) => current.map((row) => (row.key === key ? { ...row, [field]: value, ...(field === "code" ? { read: null } : {}) } : row)));
  /** O que o código traz só confere com o título: o valor e o vencimento da nota não mudam sozinhos. */
  const read = (key: number, code: PaymentCode) => setRows((current) => current.map((row) => (row.key === key ? { ...row, read: code } : row)));
  const wrongCode = (row: Row) => row.read && mismatchText(row.read, { amount: parseAmount(row.amount), amountDue: dueOf(row), dueDate: row.due });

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
              <th>Código de barras</th>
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
                  {checked?.titles[index]?.due && <small className={styles.warning}>combinado {dayText(checked.titles[index].due)}</small>}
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
                    {field === "fee" && checked != null && checked.titles[index]?.fee !== null && (
                      <small className={styles.warning}>combinado {moneyText(checked.titles[index]?.fee ?? 0)}</small>
                    )}
                  </td>
                ))}
                <td>{dueOf(row) === null ? "—" : moneyText(dueOf(row) ?? 0)}</td>
                <td>
                  <input type="hidden" name={`code-${row.key}`} value={row.code} />
                  <PaymentCodeField
                    compact
                    label={`Código de barras do título ${index + 1}`}
                    value={row.code}
                    onChange={(code) => update(row.key, "code", code)}
                    onRead={(code) => read(row.key, code)}
                  />
                  {wrongCode(row) && <small className={styles.warning}>{wrongCode(row)}</small>}
                </td>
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
              <th colSpan={2} />
            </tr>
          </tfoot>
        </table>
      </div>
      <div>
        <button
          type="button"
          onClick={() => {
            setRows([...rows, { key: nextKey, number: "", due: rows.at(-1)?.due ?? "", amount: "", discount: "", surcharge: "", fee: "", code: "", read: null }]);
            setNextKey(nextKey + 1);
          }}
        >
          Acrescentar título
        </button>
      </div>

      {payable.agreement && checked && (
        <p className={outside ? styles.warning : styles.success} role="status">
          Combinado com o fornecedor{payable.agreement.branch_exception && " para esta filial"}:{" "}
          {[checked.option && optionText(checked.option), feeText(payable.agreement.bank_fee)].filter(Boolean).join("; ")}.{" "}
          {checked.count !== null && `São ${rows.length} ${rows.length === 1 ? "título" : "títulos"} aqui e ${checked.count} no combinado. `}
          {outside ? "Os títulos estão fora do combinado: confira com o fornecedor. Dá para lançar assim mesmo." : "Os títulos estão de acordo."}
        </p>
      )}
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
          {confirmed.agreed_terms && (
            <p className={styles.hint}>
              Combinado com o fornecedor no dia do lançamento:{" "}
              {[
                confirmed.agreed_terms.method &&
                  confirmed.agreed_terms.days &&
                  optionText({ method: confirmed.agreed_terms.method, days: confirmed.agreed_terms.days, discount_percent: confirmed.agreed_terms.discount_percent ?? 0 }),
                feeText(confirmed.agreed_terms.bank_fee ?? null),
              ]
                .filter(Boolean)
                .join("; ")}
              .
              {confirmed.agreed_terms.days && confirmed.agreed_terms.days.length !== confirmed.agreed_terms.titles && (
                <span className={styles.warning}>
                  {" "}
                  A nota foi lançada com {confirmed.agreed_terms.titles} {confirmed.agreed_terms.titles === 1 ? "título" : "títulos"}.
                </span>
              )}
            </p>
          )}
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
                  <th>Código de barras</th>
                  <th>Situação</th>
                </tr>
              </thead>
              <tbody>
                {confirmed.titles.map((title) => (
                  <tr key={title.line}>
                    <td>{title.line}</td>
                    <td>{title.number ?? ""}</td>
                    <td>
                      {dayText(title.due_date)}
                      {title.agreed_due_date && title.due_date < title.agreed_due_date && <small className={styles.warning}>combinado {dayText(title.agreed_due_date)}</small>}
                    </td>
                    <td>{moneyText(title.amount)}</td>
                    <td>
                      {moneyText(title.amount_due ?? title.amount)}
                      {title.agreed_bank_fee != null && (title.bank_fee ?? 0) > title.agreed_bank_fee && (
                        <small className={styles.warning}>
                          taxa de {moneyText(title.bank_fee ?? 0)}, combinado {moneyText(title.agreed_bank_fee)}
                        </small>
                      )}
                    </td>
                    <td>
                      {title.barcode ? (
                        <>
                          <span title={title.barcode}>{shortLine(title.barcode)}</span> <CopyCode line={title.barcode} title={`título ${title.line}`} />
                        </>
                      ) : (
                        "—"
                      )}
                    </td>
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
