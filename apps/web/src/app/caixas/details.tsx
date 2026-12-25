"use client";

import Link from "next/link";
import { useMemo, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText } from "../vendas/labels";
import { changePayment } from "./actions";
import cash from "./caixas.module.css";
import { amountIn, DRAWER_METHODS, type Entry, type EntryLine, isReturn, kindText, lineText, methodLabel, methodsInside, noteText, sumTotals, type Totals } from "./labels";

export interface PaymentForm {
  id: string;
  name: string;
  kind: string;
}

/** Forma de um pagamento: troca na hora entre as formas que passam pela gaveta. */
function FormPicker({ sessionId, line, forms, methods, onError }: { sessionId: string; line: EntryLine; forms: PaymentForm[]; methods: string[]; onError: (error?: ApiError) => void }) {
  const [pending, start] = useTransition();
  const sale = line.source === "sale";
  const options = sale ? forms.map((form) => ({ id: form.id, name: form.name })) : methods.map((id) => ({ id, name: methodLabel(id) }));
  const value = sale ? (line.form_id ?? "") : line.method;
  // Venda antiga (sem a forma guardada) ou forma desativada: aparece como está, sem poder ser escolhida de novo.
  const missing = !options.some((option) => option.id === value);
  return (
    <select
      aria-label={`Forma de pagamento de ${brl(line.amount)}`}
      value={value}
      disabled={pending}
      onChange={(event) => {
        const target = event.target.value;
        start(async () => {
          onError(undefined);
          onError((await changePayment(sessionId, line.source!, line.payment_id!, target)).error);
        });
      }}
    >
      {missing && (
        <option value={value} disabled>
          {lineText(line)}
        </option>
      )}
      {options.map((option) => (
        <option key={option.id} value={option.id}>
          {option.name}
        </option>
      ))}
    </select>
  );
}

/** Tudo o que passou pelo caixa, em ordem de horário, com a soma de cada forma nos cards. */
export function SessionDetails({ sessionId, entries, totals, forms, outsideMethods, editable, userId }: {
  sessionId: string;
  entries: Entry[];
  totals: Totals;
  /** Só as que fazem parte do fechamento deste caixa. */
  forms: PaymentForm[];
  outsideMethods: string[];
  editable: boolean;
  userId: string;
}) {
  const [error, setError] = useState<ApiError>();
  const methods = useMemo(() => methodsInside([{ outside_methods: outsideMethods }]), [outsideMethods]);
  const columns = useMemo<DataTableColumn<Entry>[]>(
    () => [
      dateColumn("moved_at", "Horário", (entry) => entry.moved_at, dateTimeText),
      textColumn("kind", "Movimento", (entry) => kindText(entry.kind)),
      {
        ...textColumn<Entry>("code", "Documento", (entry) => entry.code),
        render: (entry) =>
          entry.return_id ? <Link href={`/devolucoes/${entry.return_id}`}>{entry.code}</Link> : entry.sale_id ? <Link href={`/vendas/${entry.sale_id}`}>{entry.code}</Link> : entry.code,
      },
      textColumn("customer", "Cliente", (entry) => entry.customer_name),
      {
        id: "form",
        label: "Forma de pagamento",
        text: (entry) => entry.lines.filter((line) => line.source).map(lineText).join(", "),
        sort: (entry) => entry.lines.filter((line) => line.source).map(lineText).join(", "),
        render: (entry) => {
          const paid = entry.lines.filter((line) => line.source);
          return (
            <span className={cash.forms}>
              {paid.map((line) => (
                <span key={line.payment_id} className={cash.formLine}>
                  {editable && !entry.canceled && DRAWER_METHODS.includes(line.method) ? (
                    <FormPicker sessionId={sessionId} line={line} forms={forms} methods={methods.map((method) => method.id).filter((id) => DRAWER_METHODS.includes(id))} onError={setError} />
                  ) : (
                    lineText(line)
                  )}
                  {paid.length > 1 && <small>{brl(line.amount)}</small>}
                </span>
              ))}
            </span>
          );
        },
      },
      { ...numberColumn<Entry>("total", "Total", (entry) => (entry.lines.length > 0 ? entry.total : null), brl), render: (entry) => (entry.lines.length > 0 ? <strong>{brl(entry.total)}</strong> : null) },
      ...methods.map((method) => numberColumn<Entry>(method.id, method.label, (entry) => amountIn(entry, method.id), brl)),
      textColumn("person", "Quem fez", (entry) => entry.person_name),
      textColumn("note", "Observação", noteText),
    ],
    [sessionId, forms, methods, editable],
  );
  const cards = methods.filter((method) => DRAWER_METHODS.includes(method.id) || (totals[method.id] ?? 0) !== 0);
  const total = sumTotals(totals);
  return (
    <div className={cash.panel}>
      <div className={cash.cards}>
        {cards.map((method) => (
          <div key={method.id} className={cash.card}>
            <span>{method.label}</span>
            <strong className={(totals[method.id] ?? 0) < 0 ? cash.negative : undefined}>{brl(totals[method.id] ?? 0)}</strong>
          </div>
        ))}
        <div className={cash.card} data-main="">
          <span>Total</span>
          <strong className={total < 0 ? cash.negative : undefined}>{brl(total)}</strong>
        </div>
      </div>
      {editable && (
        <p className={styles.hint}>
          Trocar a forma de pagamento recalcula o caixa na hora e fica no histórico. A NFC-e já emitida e o desconto da venda não mudam. Convênio,
          crediário, cashback e crédito de devolução mexem na conta do cliente e não são trocados aqui.
        </p>
      )}
      <ErrorNotice error={error} />
      <DataTable
        rows={entries}
        columns={columns}
        storageKey={`suri.tabela.caixa-detalhes.${userId}`}
        rowKey={(entry) => entry.id}
        defaultSort={{ id: "moved_at", desc: false }}
        resetKey={sessionId}
        itemLabel={["movimento", "movimentos"]}
        emptyText="Nenhum movimento neste caixa."
        rowTone={(entry) => (isReturn(entry) ? "negative" : undefined)}
      />
    </div>
  );
}
