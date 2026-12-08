"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { type FiscalFormState, refreshFiscalTables } from "./actions";

/** Baixa as tabelas de NCM e NBS na hora; a situação acima mostra o andamento. */
export function RefreshTablesButton({ running }: { running: boolean }) {
  const [state, action, pending] = useActionState<FiscalFormState, FormData>(refreshFiscalTables, {});
  return (
    <form action={action} className={styles.inline}>
      <button type="submit" disabled={pending || running}>
        {running ? "Baixando as tabelas..." : "Atualizar agora"}
      </button>
      {state.done && !running && (
        <p className={styles.hint} role="status">
          Download pedido. Leva alguns minutos; recarregue a tela para ver a situação.
        </p>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}
