"use client";

import { useEffect, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import dialogs from "../notas/entrada.module.css";
import { extendDiscounts } from "./actions";
import own from "./extension.module.css";
import { brasiliaDay, type DiscountRow, extendedDay, type ExtensionChoice, extensionProblem, lastValidDay, shortDay } from "./format";

const QUICK_DAYS = [7, 15, 30];

const doneText = (extended: number, renewed: number) =>
  [
    extended > 0 && (extended === 1 ? "1 desconto prorrogado." : `${extended} descontos prorrogados.`),
    renewed > 0 && (renewed === 1 ? "1 desconto vencido volta a valer hoje." : `${renewed} descontos vencidos voltam a valer hoje.`),
  ]
    .filter(Boolean)
    .join(" ");

/** Prorroga um ou vários descontos: mostra o fim atual e o novo de cada um antes de gravar. */
export function ExtendDialog({
  rows,
  withoutEnd,
  target,
  onClose,
  onDone,
}: {
  rows: DiscountRow[];
  /** Marcados que não têm data final e por isso ficam de fora. */
  withoutEnd: number;
  target: (row: DiscountRow) => string;
  onClose: () => void;
  onDone: (message: string) => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [today] = useState(() => brasiliaDay(new Date()));
  const [choice, setChoice] = useState<ExtensionChoice>({ day: "" });
  const [error, setError] = useState<ApiError>();
  const [refused, setRefused] = useState<Record<string, string>>({});
  const [pending, start] = useTransition();
  useEffect(() => {
    if (dialog.current && !dialog.current.open) dialog.current.showModal();
  }, []);

  const list = rows.map((row) => {
    const validTo = row.valid_to as string;
    const end = extendedDay(validTo, choice, today);
    return { row, last: lastValidDay(validTo), end, problem: end ? extensionProblem(validTo, end, today) : null };
  });
  const ready = list.every((item) => item.end && !item.problem);
  const expired = rows.some((row) => row.status === "expired");
  const choose = (next: ExtensionChoice) => {
    setChoice(next);
    setRefused({});
    setError(undefined);
  };

  const save = () =>
    start(async () => {
      setError(undefined);
      const result = await extendDiscounts(list.map((item) => ({ id: item.row.id, end: item.end })));
      if (result.error) return setError(result.error);
      if (result.errors && result.errors.length > 0) return setRefused(Object.fromEntries(result.errors.map((item) => [item.id, item.message])));
      onDone(doneText(result.extended ?? 0, result.renewed ?? 0));
      dialog.current?.close();
    });

  return (
    <dialog ref={dialog} className={`${dialogs.dialog} ${own.wide}`} aria-labelledby="prorrogar-descontos" onClose={onClose}>
      <div className={dialogs.dialogBody}>
        <h2 id="prorrogar-descontos">{rows.length === 1 ? "Prorrogar desconto" : `Prorrogar ${rows.length} descontos`}</h2>
        <p className={dialogs.dialogHint}>
          Só a data final muda; ela vale até o fim do dia.
          {expired && " O desconto vencido volta como um novo, igual, começando hoje."}
          {withoutEnd > 0 &&
            (withoutEnd === 1 ? " 1 marcado não tem data final e fica como está." : ` ${withoutEnd} marcados não têm data final e ficam como estão.`)}
        </p>
        <div className={own.choices}>
          <label>
            Nova data final
            <input
              type="date"
              min={today}
              value={"day" in choice ? choice.day : ""}
              onChange={(event) => choose({ day: event.target.value })}
            />
          </label>
          {QUICK_DAYS.map((days) => (
            <button key={days} type="button" aria-pressed={"days" in choice && choice.days === days} onClick={() => choose({ days })}>
              +{days} dias
            </button>
          ))}
        </div>
        <div className={own.list}>
          <table>
            <thead>
              <tr>
                <th>Desconto</th>
                <th>Fim atual</th>
                <th>Novo fim</th>
              </tr>
            </thead>
            <tbody>
              {list.map(({ row, last, end, problem }) => (
                <tr key={row.id}>
                  <td>
                    <strong>{row.name}</strong>
                    <small>
                      {target(row)} · {row.branch_id ? row.branch_name : "Rede inteira"}
                    </small>
                    {(refused[row.id] || problem) && (
                      <small className={own.problem} role="alert">
                        {refused[row.id] || problem}
                      </small>
                    )}
                  </td>
                  <td>
                    {shortDay(last)}
                    {row.status === "expired" && <small>Vencido</small>}
                  </td>
                  <td>{end ? <strong>{shortDay(end)}</strong> : "—"}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        {Object.keys(refused).length > 0 && (
          <p role="alert">Nada foi gravado. Confira os descontos marcados acima.</p>
        )}
        <ErrorNotice error={error} />
        <div className={dialogs.dialogActions}>
          <button type="button" onClick={() => dialog.current?.close()} disabled={pending}>
            Voltar
          </button>
          <button type="submit" onClick={save} disabled={pending || !ready}>
            Prorrogar
          </button>
        </div>
      </div>
    </dialog>
  );
}
