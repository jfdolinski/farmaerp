"use client";

import { useActionState, useEffect, useRef } from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../produtos/ui";
import styles from "../terminais/page.module.css";
import { clearFlowKey, type FlowFormState, setFlowKey } from "./actions";

export interface FlowKeyRow {
  branch_id: string;
  branch_name: string;
  company_name: string;
  key_prefix: string | null;
  key_updated_at: string | null;
  /** O Flow recusou a chave: a filial não envia até esta hora (ou até trocar a chave). */
  refused_until: string | null;
  waiting: number;
  failed: number;
}

const dateText = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const timeText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

/**
 * Chave do Flow de uma filial. A chave é conferida no Flow antes de ser guardada (cifrada); a tela
 * mostra só o começo dela.
 */
export function FlowKeyForm({ row }: { row: FlowKeyRow }) {
  const [state, action, pending] = useActionState<FlowFormState, FormData>(setFlowKey, {});
  const [cleared, clear, clearing] = useActionState<FlowFormState, FormData>(clearFlowKey, {});
  const form = useRef<HTMLFormElement>(null);
  useEffect(() => {
    if (state.done) form.current?.reset();
  }, [state]);
  return (
    <>
      <p className={row.key_prefix ? styles.hint : styles.warning}>
        {row.key_prefix
          ? `Chave em uso: ${row.key_prefix}…, cadastrada em ${dateText(row.key_updated_at ?? "")}. A chave completa fica guardada e não é mostrada.`
          : "Sem chave do Flow: as vendas com entrega desta filial ficam esperando na fila."}
      </p>
      {row.refused_until && (
        <p className={styles.warning}>
          O Flow recusou esta chave. A filial para de enviar até {timeText(row.refused_until)}, ou até você cadastrar a chave certa.
        </p>
      )}
      <p className={styles.hint}>
        {row.waiting === 1 ? "1 entrega esperando envio" : `${row.waiting} entregas esperando envio`}
        {row.failed > 0 && ` · ${row.failed === 1 ? "1 recusada" : `${row.failed} recusadas`} (o motivo aparece na venda)`}.
      </p>
      <form ref={form} action={action} onSubmit={keepValues(action)} className={styles.stack} autoComplete="off">
        <input type="hidden" name="branchId" value={row.branch_id} />
        <div className={styles.inline}>
          <label>
            {row.key_prefix ? "Trocar a chave" : "Chave da filial no Flow"}
            <input type="password" name="key" required maxLength={210} placeholder="flw_..." autoComplete="new-password" />
          </label>
          <button type="submit" disabled={pending}>
            {pending ? "Conferindo no Flow..." : "Salvar chave"}
          </button>
        </div>
        <ErrorNotice error={state.error} />
        {state.done && <p className={styles.hint}>Chave conferida no Flow e salva.</p>}
      </form>
      {row.key_prefix && (
        <form action={clear}>
          <input type="hidden" name="branchId" value={row.branch_id} />
          <button type="submit" disabled={clearing}>
            Tirar a chave
          </button>
          <ErrorNotice error={cleared.error} />
        </form>
      )}
    </>
  );
}
