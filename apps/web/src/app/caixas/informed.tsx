"use client";

import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { formatDecimalText, MONEY } from "../shell/decimal-field";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText } from "../vendas/labels";
import { changeCounts, finishReview, reopenReview, type CashActionState } from "./actions";
import cash from "./caixas.module.css";
import { breakdownText, differenceText, historyText, methodLabel, parseMoney, type HistoryEvent, type Situation } from "./labels";
import { ReasonInput } from "../shell/reason-input";

export interface CountRow {
  method: string;
  counted: number | null;
  original: number | null;
  expected: number;
  difference: number | null;
  /** Quantidade de cada cédula e moeda (valor em centavos), quando o operador contou assim. */
  breakdown: Record<string, number> | null;
}

const field = (value: number | null) => (value ?? 0).toFixed(2).replace(".", ",");
const sum = (rows: CountRow[], pick: (row: CountRow) => number | null) => Math.round(rows.reduce((total, row) => total + (pick(row) ?? 0), 0) * 100) / 100;

/** Computado × informado de cada forma, a correção com motivo e a conclusão da conferência. */
export function InformedValues({ sessionId, counts, situation, canReview, alerts, history, closingNote }: {
  sessionId: string;
  counts: CountRow[];
  situation: Situation;
  canReview: boolean;
  alerts: string[];
  history: HistoryEvent[];
  closingNote: string | null;
}) {
  const [mode, setMode] = useState<"view" | "edit" | "reopen">("view");
  const [values, setValues] = useState<Record<string, string>>({});
  const [reason, setReason] = useState("");
  const [error, setError] = useState<ApiError>();
  const [pending, start] = useTransition();
  const closed = situation !== "open";
  const breakdown = counts.find((row) => row.breakdown)?.breakdown;
  const editing = mode === "edit" && situation === "review";

  const open = (next: "edit" | "reopen") => {
    setValues(Object.fromEntries(counts.map((row) => [row.method, field(row.counted)])));
    setReason("");
    setError(undefined);
    setMode(next);
  };
  const run = (action: () => Promise<CashActionState>) =>
    start(async () => {
      setError(undefined);
      const result = await action();
      if (result.error) setError(result.error);
      else setMode("view");
    });
  const bad = (row: CountRow) => parseMoney(values[row.method] ?? "") === null;
  const goodReason = reason.trim().length >= 5;
  const reasonField = (label: string, place: "cash.informed" | "cash.reopen") => (
    <label className={cash.reason}>
      {label}
      <ReasonInput place={place} onValue={setReason} required />
    </label>
  );

  return (
    <div className={cash.panel}>
      <section className={styles.card}>
        <h2>Computado e informado</h2>
        <p className={styles.hint}>
          {closed
            ? "Computado é o que o sistema somou no caixa; informado é o que o operador digitou ao fechar, sem ver o computado."
            : "O caixa ainda está aberto no PDV: o computado é o de agora, e o informado aparece quando o operador fechar."}
        </p>
        <div className={`${styles.tableWrap} ${cash.counts}`}>
          <table>
            <thead>
              <tr>
                <th>Forma</th>
                <th>Computado</th>
                <th>Informado</th>
                <th>Diferença</th>
              </tr>
            </thead>
            <tbody>
              {counts.map((row) => (
                <tr key={row.method}>
                  <td>{methodLabel(row.method)}</td>
                  <td>{brl(row.expected)}</td>
                  <td>
                    {editing ? (
                      <>
                        <input
                          inputMode="decimal"
                          aria-label={`Valor informado em ${methodLabel(row.method)}`}
                          aria-invalid={bad(row)}
                          value={values[row.method] ?? ""}
                          onChange={(event) => setValues({ ...values, [row.method]: event.target.value })}
                          onBlur={(event) => setValues({ ...values, [row.method]: formatDecimalText(event.target.value, MONEY) })}
                        />
                        {bad(row) && <small className={styles.warning}>Digite um valor, como 150,00</small>}
                      </>
                    ) : (
                      brl(row.counted)
                    )}
                    {!editing && row.original !== null && row.original !== row.counted && <span className={cash.original}>o operador digitou {brl(row.original)}</span>}
                  </td>
                  <td className={row.difference ? styles.warning : undefined}>{differenceText(row.difference)}</td>
                </tr>
              ))}
              <tr>
                <td>
                  <strong>Total</strong>
                </td>
                <td>
                  <strong>{brl(sum(counts, (row) => row.expected))}</strong>
                </td>
                <td>
                  <strong>{closed ? brl(sum(counts, (row) => row.counted)) : "—"}</strong>
                </td>
                <td>
                  <strong>{closed ? differenceText(sum(counts, (row) => row.difference)) : "—"}</strong>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        {breakdown && <p>Contagem do dinheiro pelo operador: {breakdownText(breakdown)}</p>}
        {closingNote && <p>Observação do operador: {closingNote}</p>}

        {canReview && situation === "review" && mode === "view" && (
          <div className={cash.buttons}>
            <button type="button" disabled={pending} onClick={() => run(() => finishReview(sessionId))}>
              {pending ? "Concluindo..." : "Concluir conferência"}
            </button>
            <button type="button" disabled={pending} onClick={() => open("edit")}>
              Alterar valores
            </button>
          </div>
        )}
        {editing && (
          <form
            className={cash.panel}
            onSubmit={(event) => {
              event.preventDefault();
              const next = Object.fromEntries(counts.map((row) => [row.method, parseMoney(values[row.method] ?? "") ?? 0]));
              run(() => changeCounts(sessionId, next, reason.trim()));
            }}
          >
            {reasonField("Motivo da alteração", "cash.informed")}
            <div className={cash.buttons}>
              <button type="submit" disabled={pending || !goodReason || counts.some(bad)}>
                {pending ? "Gravando..." : "Gravar valores"}
              </button>
              <button type="button" disabled={pending} onClick={() => setMode("view")}>
                Cancelar
              </button>
            </div>
          </form>
        )}
        {canReview && situation === "closed" && mode !== "reopen" && (
          <div className={cash.buttons}>
            <button type="button" onClick={() => open("reopen")}>
              Reabrir conferência
            </button>
          </div>
        )}
        {mode === "reopen" && situation === "closed" && (
          <form
            className={cash.panel}
            onSubmit={(event) => {
              event.preventDefault();
              run(() => reopenReview(sessionId, reason.trim()));
            }}
          >
            {reasonField("Motivo da reabertura", "cash.reopen")}
            <div className={cash.buttons}>
              <button type="submit" disabled={pending || !goodReason}>
                {pending ? "Reabrindo..." : "Reabrir"}
              </button>
              <button type="button" disabled={pending} onClick={() => setMode("view")}>
                Cancelar
              </button>
            </div>
          </form>
        )}
        <ErrorNotice error={error} />
      </section>

      {alerts.length > 0 && (
        <section className={styles.card}>
          <h2>Alertas</h2>
          <ul className={styles.bullets}>
            {alerts.map((alert, index) => (
              <li key={index}>{alert}</li>
            ))}
          </ul>
        </section>
      )}

      {history.length > 0 && (
        <section className={styles.card}>
          <h2>Histórico da conferência</h2>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Quando</th>
                  <th>Quem</th>
                  <th>O que mudou</th>
                  <th>Motivo</th>
                </tr>
              </thead>
              <tbody>
                {history.map((event) => (
                  <tr key={event.id}>
                    <td>{dateTimeText(event.at)}</td>
                    <td>{event.user_name}</td>
                    <td>{historyText(event)}</td>
                    <td>{event.reason ?? "—"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>
      )}
    </div>
  );
}
