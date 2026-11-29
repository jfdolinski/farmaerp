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
  /** Última busca de pedidos que terminou bem e o motivo da última que não terminou. */
  orders_polled_at: string | null;
  orders_error: string | null;
}

/** Pedido do Flow recusado pela loja, com o motivo. */
export interface FlowRejection {
  branch_id: string;
  external_id: string;
  error_code: "FA662" | "FA663" | "FA664";
  error_detail: string | null;
  received_at: string;
}

const REJECTION: Record<FlowRejection["error_code"], string> = {
  FA662: "pedido fora do formato",
  FA663: "produto que a loja não vende",
  FA664: "produto sem preço na loja",
};

/** Motivo curto da busca que não terminou, em palavras. */
const POLL_ERRORS: Record<string, string> = {
  timeout: "o Flow demorou a responder",
  network: "sem conexão com o Flow",
  invalid_response: "o Flow mandou um pedido fora do formato",
};
const pollErrorText = (value: string) => POLL_ERRORS[value] ?? value;
/** "Item 2." vira " (item 2)"; outros detalhes não aparecem. */
const itemText = (detail: string | null) => {
  const match = detail ? /^Item (\d+)\b/.exec(detail) : null;
  return match ? ` (item ${match[1]})` : "";
};

const dateText = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const timeText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

/**
 * Chave do Flow de uma filial. A chave é conferida no Flow antes de ser guardada (cifrada); a tela
 * mostra só o começo dela.
 */
export function FlowKeyForm({ row, rejections }: { row: FlowKeyRow; rejections: FlowRejection[] }) {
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
      {row.key_prefix && (
        <p className={row.orders_error ? styles.warning : styles.hint}>
          {row.orders_polled_at
            ? `Pedidos do Flow buscados pela última vez em ${timeText(row.orders_polled_at)}`
            : "Pedidos do Flow ainda não buscados"}
          {row.orders_error
            ? `. A última busca não terminou: ${pollErrorText(row.orders_error)}.`
            : ". Os pedidos novos viram orçamento F no caixa."}
        </p>
      )}
      {row.key_prefix && (
        <p className={styles.hint}>
          Aviso do Flow para esta filial: <code>{`/integrations/flow/branches/${row.branch_id}/webhook`}</code>, no endereço da API do
          FarmaERP.
        </p>
      )}
      {rejections.length > 0 && (
        <>
          <p className={styles.warning}>
            {rejections.length === 1 ? "1 pedido do Flow recusado" : `${rejections.length} pedidos do Flow recusados`} nos
            últimos 7 dias:
          </p>
          <ul className={styles.hint}>
            {rejections.map((r) => (
              <li key={r.external_id}>
                Pedido {r.external_id} em {timeText(r.received_at)}: {REJECTION[r.error_code]}
                {itemText(r.error_detail)}.
              </li>
            ))}
          </ul>
        </>
      )}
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
