"use client";

import { useActionState, useEffect, useRef } from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../shell/keep-values";
import { ReasonInput } from "../shell/reason-input";
import page from "../terminais/page.module.css";
import { dismissSummaries, type ItemFormState, restoreSummary } from "./actions";
import styles from "./entrada.module.css";
import { dateText, dateTimeText, moneyText } from "./format";
import type { SummaryRow } from "./ui";

/** Confirma, com o motivo, a saída das notas escolhidas da lista Aguardando ciência. */
export function SummaryDismissDialog({ rows, onClose, onDone }: { rows: SummaryRow[]; onClose: () => void; onDone: (notice: string) => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [state, action, pending] = useActionState<ItemFormState, FormData>(dismissSummaries, {});
  useEffect(() => {
    dialog.current?.showModal();
  }, []);
  useEffect(() => {
    if (state.done) onDone(state.notice ?? "");
  }, [state, onDone]);
  return (
    <dialog
      ref={dialog}
      className={styles.dialog}
      aria-labelledby="tirar-resumo-titulo"
      onClose={onClose}
      onClick={(event) => {
        // Clique fora da caixa fecha.
        if (event.target === dialog.current) dialog.current?.close();
      }}
    >
      <form action={action} onSubmit={keepValues(action)} className={styles.dialogBody}>
        <h2 id="tirar-resumo-titulo">Tirar da lista</h2>
        <p>
          {rows.length === 1 ? (
            <>
              Nota de <strong>{rows[0].emitter_name}</strong>, {dateText(rows[0].issued_at)}, {moneyText(rows[0].total)}.
            </>
          ) : (
            <strong>{rows.length} notas marcadas.</strong>
          )}
        </p>
        <p>
          Só limpa esta lista: nada é enviado à Sefaz, e a nota pode voltar por &ldquo;Tiradas da lista&rdquo;. Se o XML completo chegar, ela
          aparece na entrada normalmente.
        </p>
        {rows.map((row) => (
          <input key={row.id} type="hidden" name="ids" value={row.id} />
        ))}
        <label>
          Motivo
          <ReasonInput place="purchase.summary_dismiss" required />
        </label>
        <ErrorNotice error={state.error} />
        <div className={styles.dialogActions}>
          <button type="button" onClick={() => dialog.current?.close()}>
            Voltar
          </button>
          <button type="submit" className={styles.discardConfirm} disabled={pending}>
            {pending ? "Tirando…" : "Tirar da lista"}
          </button>
        </div>
      </form>
    </dialog>
  );
}

function RestoreButton({ row }: { row: SummaryRow }) {
  const [state, action, pending] = useActionState<ItemFormState, FormData>(restoreSummary, {});
  return (
    <form action={action}>
      <input type="hidden" name="id" value={row.id} />
      <button type="submit" disabled={pending} aria-label={`Voltar para a lista a nota de ${row.emitter_name}`}>
        {pending ? "Voltando…" : "Voltar para a lista"}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** As que saíram da lista, recolhidas: quem tirou, quando e por quê. */
export function DismissedSummaries({ rows }: { rows: SummaryRow[] }) {
  if (rows.length === 0) return null;
  return (
    <details>
      <summary>Tiradas da lista ({rows.length})</summary>
      <div className={page.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Emitente</th>
              <th>Filial</th>
              <th>Emissão</th>
              <th>Valor</th>
              <th>Tirada da lista</th>
              <th>
                <span className={page.hint}>Voltar</span>
              </th>
            </tr>
          </thead>
          <tbody>
            {rows.map((row) => (
              <tr key={row.id}>
                <td>
                  {row.emitter_name}
                  <small className={page.hint}> {row.emitter_document}</small>
                </td>
                <td>{row.branch_name}</td>
                <td>{dateText(row.issued_at)}</td>
                <td>{moneyText(row.total)}</td>
                <td>
                  {row.dismissed_by_name ?? "Usuário"}, {row.dismissed_at ? dateTimeText(row.dismissed_at) : ""}
                  <small className={page.hint}> {row.dismiss_reason}</small>
                </td>
                <td>{row.can_manage && <RestoreButton row={row} />}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </details>
  );
}
