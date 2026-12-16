"use client";

import Link from "next/link";
import { useActionState, useTransition } from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import { type KeyRequestState, refreshKeyRequests, requestByKey } from "./key-request-actions";

export interface KeyRequestRow {
  id: string;
  branch_name: string;
  access_key: string;
  status: "pending" | "done" | "failed";
  awareness_at: string | null;
  attempts: number;
  message: string | null;
  invoice_id: string | null;
  requested_by_name: string | null;
  created_at: string;
}

/** A chave em blocos de 4, como no DANFE. */
const keyText = (key: string) => key.replace(/(.{4})/g, "$1 ").trim();
const whenText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

/** Espera até a próxima tentativa: curta no começo, no máximo 60 (a conta de app.key_request_wait_minutes). */
export const nextWaitMinutes = (attempts: number) => [2, 2, 5, 10, 20, 30][Math.max(attempts, 0)] ?? 60;

function Situation({ row }: { row: KeyRequestRow }) {
  if (row.status === "done" && row.invoice_id) {
    return (
      <>
        <span className={`${styles.badge} ${styles.active}`}>Nota chegou</span>{" "}
        <Link href={`/notas/${row.invoice_id}`}>Abrir a nota</Link>
      </>
    );
  }
  if (row.status === "failed") {
    return (
      <>
        <span className={`${styles.badge} ${styles.revoked}`}>Não liberada</span>
        {row.message && <small className={styles.warning}> {row.message}</small>}
      </>
    );
  }
  return (
    <>
      <span className={`${styles.badge} ${styles.pending}`}>Buscando na Sefaz</span>
      <small className={styles.hint}>
        {" "}
        {row.attempts === 0
          ? "Sai em instantes."
          : `${row.awareness_at ? "Ciência registrada. " : ""}Tentativa ${row.attempts}; a próxima em até ${nextWaitMinutes(row.attempts)} minutos.`}
        {row.message ? ` Última resposta: ${row.message}` : ""}
      </small>
    </>
  );
}

/**
 * Busca pela chave de acesso (3º caminho da nota, depois do download e do e-mail). Registra a
 * ciência da operação na Sefaz em nome da empresa e baixa o XML com o certificado da filial.
 */
export function KeyRequestPanel({
  branches,
  rows,
}: {
  branches: { id: string; name: string }[];
  rows: KeyRequestRow[];
}) {
  const [state, action, pending] = useActionState<KeyRequestState, FormData>(requestByKey, {});
  const [refreshing, startRefresh] = useTransition();

  return (
    <div className={styles.stack}>
      <p className={styles.hint}>
        Digite os 44 números da chave que estão no DANFE. O sistema registra a ciência da operação na Sefaz em nome da
        empresa e baixa o XML com o certificado da filial. A nota chega já confirmada pela Sefaz.
      </p>
      <form action={action} onSubmit={keepValues(action)} className={styles.inline}>
        <label>
          Filial
          <select name="branchId" required defaultValue={branches.length === 1 ? branches[0].id : ""}>
            {branches.length !== 1 && (
              <option value="" disabled>
                Escolha a filial
              </option>
            )}
            {branches.map((branch) => (
              <option key={branch.id} value={branch.id}>
                {branch.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Chave de acesso
          <input
            name="accessKey"
            required
            inputMode="numeric"
            autoComplete="off"
            maxLength={60}
            size={54}
            placeholder="0000 0000 0000 0000 0000 0000 0000 0000 0000 0000 0000"
            key={state.doneAt ?? "key"}
          />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Pedindo..." : "Buscar pela chave"}
        </button>
      </form>
      {state.error && <ErrorNotice error={state.error} />}
      {state.doneAt && !pending && <p className={styles.success}>Busca pedida. A nota aparece aqui quando a Sefaz liberar o XML.</p>}
      {rows.length > 0 && (
        <>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Chave</th>
                  <th>Filial</th>
                  <th>Pedida</th>
                  <th>Situação</th>
                </tr>
              </thead>
              <tbody>
                {rows.map((row) => (
                  <tr key={row.id}>
                    <td>
                      <small>{keyText(row.access_key)}</small>
                    </td>
                    <td>{row.branch_name}</td>
                    <td>
                      {whenText(row.created_at)}
                      {row.requested_by_name && <small className={styles.hint}> por {row.requested_by_name}</small>}
                    </td>
                    <td>
                      <Situation row={row} />
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          <div className={styles.inline}>
            <button type="button" disabled={refreshing} onClick={() => startRefresh(() => refreshKeyRequests())}>
              {refreshing ? "Atualizando..." : "Atualizar situação"}
            </button>
          </div>
        </>
      )}
    </div>
  );
}
