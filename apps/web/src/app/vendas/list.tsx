"use client";

import Link from "next/link";
import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import { limitSelection } from "../shell/selection-limit";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText, FISCAL_LABELS, PAYMENT_LABELS, PRINT_LABELS, PRINT_PROBLEMS, SITUATION_LABELS } from "./labels";
import { requestResendMany } from "./resend-actions";
import { resendSummary, type SaleResendResult, STORE_LIMIT } from "./resend-logic";

export interface SaleRow {
  id: string;
  code: string;
  branch_name: string;
  terminal_name: string;
  sold_at: string;
  operator_name: string;
  customer_name: string | null;
  total: string;
  item_count: number;
  payment_methods: string[];
  fiscal_status: string;
  alert_count: number;
  /** normal, partially_returned, returned ou canceled. */
  situation: string;
  /** Esta pessoa pode pedir a nota de novo ao caixa. */
  can_resend: boolean;
  /** Já há um pedido esperando o caixa. */
  resend_requested: boolean;
  /** Última situação da impressão dos comprovantes (null: nada registrado). */
  print_outcome: string | null;
}

const situationText = (row: SaleRow) => (row.situation === "normal" ? "Normal" : (SITUATION_LABELS[row.situation] ?? row.situation));
const fiscalText = (row: SaleRow) =>
  `${FISCAL_LABELS[row.fiscal_status] ?? row.fiscal_status}${row.resend_requested ? " · reenvio pedido ao caixa" : ""}`;
const printText = (row: SaleRow) => (row.print_outcome ? (PRINT_LABELS[row.print_outcome] ?? row.print_outcome) : "");
const alertText = (row: SaleRow) => (row.alert_count === 0 ? "" : row.alert_count === 1 ? "1 alerta" : `${row.alert_count} alertas`);

const COLUMNS: DataTableColumn<SaleRow>[] = [
  { ...textColumn<SaleRow>("code", "Venda", (row) => row.code), render: (row) => <Link href={`/vendas/${row.id}`}>{row.code}</Link> },
  dateColumn("sold_at", "Quando", (row) => row.sold_at, dateTimeText),
  textColumn("branch", "Filial", (row) => row.branch_name),
  textColumn("terminal", "Terminal", (row) => row.terminal_name),
  textColumn("operator", "Operador", (row) => row.operator_name),
  textColumn("customer", "Cliente", (row) => row.customer_name ?? "Não identificado"),
  textColumn("payment", "Pagamento", (row) => row.payment_methods.map((method) => PAYMENT_LABELS[method] ?? method).join(", ")),
  numberColumn("items", "Itens", (row) => row.item_count, undefined, { hidden: true }),
  numberColumn("total", "Total", (row) => row.total, brl),
  {
    ...textColumn<SaleRow>("situation", "Situação", situationText),
    render: (row) => (row.situation === "normal" ? "Normal" : <span className={styles.warning}>{situationText(row)}</span>),
  },
  textColumn("fiscal", "Nota fiscal", fiscalText),
  {
    ...textColumn<SaleRow>("print", "Cupom", printText),
    render: (row) =>
      row.print_outcome && PRINT_PROBLEMS.has(row.print_outcome) ? <span className={styles.warning}>{printText(row)}</span> : printText(row),
  },
  {
    id: "alerts",
    label: "Alertas",
    text: alertText,
    sort: (row) => row.alert_count,
    render: (row) => (row.alert_count > 0 ? <span className={styles.warning}>{alertText(row)}</span> : null),
  },
];

/**
 * As vendas do período na tabela padrão; a venda com alerta fica com a linha em outra cor. As que podem ter a nota
 * pedida de novo ao caixa ganham a caixa de seleção, para pedir várias de uma vez.
 */
export function SaleTable({ rows, userId, resetKey }: { rows: SaleRow[]; userId: string; resetKey: string }) {
  const [selected, setSelected] = useState<Set<string>>(new Set());
  const [cut, setCut] = useState(0);
  const [error, setError] = useState<ApiError | undefined>();
  const [results, setResults] = useState<SaleResendResult[] | null>(null);
  const [pending, start] = useTransition();

  // A seleção vale para as linhas que estão na tela e ainda podem ser pedidas.
  const marked = rows.filter((row) => row.can_resend && selected.has(row.id)).map((row) => row.id);
  const selectable = rows.some((row) => row.can_resend);
  const mark = (next: Set<string>) => {
    const limited = limitSelection(next, STORE_LIMIT);
    setSelected(limited.selected);
    setCut(limited.cut);
  };
  const ask = () => {
    const what = marked.length === 1 ? "a nota de 1 venda" : `as notas de ${marked.length} vendas`;
    if (!window.confirm(`Pedir ao caixa para reenviar ${what}? Cada caixa recebe o pedido na próxima sincronização e transmite, refaz ou emite a nota.`)) return;
    setError(undefined);
    setResults(null);
    start(async () => {
      const answer = await requestResendMany(marked);
      if (answer.error) {
        setError(answer.error);
        return;
      }
      mark(new Set());
      setResults(answer.results ?? []);
    });
  };
  const summary = results && resendSummary(results);

  return (
    <>
      {selectable && (
        <p className={styles.hint}>
          Marque as vendas com a nota pendente, rejeitada ou em contingência para pedir ao caixa que reenvie: ele monta
          de novo a recusada e emite a que não saiu. Para mandar à Sefaz o mesmo XML, sem o caixa, use{" "}
          <Link href="/notas-fiscais">Notas fiscais</Link>.
        </p>
      )}
      <ErrorNotice error={error} />
      {summary && (
        <div role="status">
          <p className={summary.refused.length > 0 ? styles.warning : styles.success}>
            {summary.text} A resposta de cada caixa aparece na aba Auditoria da venda.
          </p>
          {summary.refused.length > 0 && (
            <ul className={styles.bullets}>
              {summary.refused.map((row) => (
                <li key={row.id}>
                  <strong>{row.code ? `Venda ${row.code}` : "Venda não encontrada"}</strong> · {row.error?.message} ({row.error?.code})
                </li>
              ))}
            </ul>
          )}
        </div>
      )}
      {cut > 0 && (
        <p className={styles.warning}>
          Vão até {STORE_LIMIT} vendas por vez: só as {STORE_LIMIT} primeiras ficaram marcadas.
        </p>
      )}
      <DataTable
        rows={rows}
        columns={COLUMNS}
        storageKey={`suri.tabela.vendas.${userId}`}
        rowKey={(row) => row.id}
        defaultSort={{ id: "sold_at", desc: true }}
        resetKey={resetKey}
        itemLabel={["venda", "vendas"]}
        emptyText="Nenhuma venda com estes filtros."
        rowTone={(row) => (row.alert_count > 0 ? "warning" : undefined)}
        selection={
          selectable
            ? { selected: new Set(marked), onChange: mark, canSelect: (row) => row.can_resend && !pending, label: (row) => `venda ${row.code}` }
            : undefined
        }
        actions={
          selectable ? (
            <>
              {marked.length > 0 && (
                <button type="button" disabled={pending} onClick={() => mark(new Set())}>
                  Desmarcar
                </button>
              )}
              <button type="button" disabled={pending || marked.length === 0} onClick={ask}>
                {pending ? "Pedindo..." : `Pedir ao caixa reenviar (${marked.length})`}
              </button>
            </>
          ) : undefined
        }
      />
    </>
  );
}
