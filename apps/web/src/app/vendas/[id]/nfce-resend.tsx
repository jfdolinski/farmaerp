"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { dateTimeText } from "../labels";
import { type NfceResendState, requestNfceResend } from "./nfce-resend-actions";

/** Pedido ao caixa para reenviar a nota: o último e se pode pedir de novo. */
export interface NfceResendInfo {
  can_request: boolean;
  last: {
    status: "pending" | "done" | "failed";
    requested_at: string;
    requested_by: string;
    result_code: string | null;
    /** Mensagem do catálogo para `result_code`, resolvida no servidor. */
    result_message?: string | null;
    result_detail: string | null;
    finished_at: string | null;
  } | null;
}

function lastText(last: NonNullable<NfceResendInfo["last"]>) {
  const asked = `Pedido ao caixa por ${last.requested_by} em ${dateTimeText(last.requested_at)}`;
  if (last.status === "pending") return `${asked}: esperando o caixa (ele recebe na próxima sincronização, com internet).`;
  if (last.status === "done") return `${asked}: o caixa reenviou em ${dateTimeText(last.finished_at ?? last.requested_at)}.`;
  const reason = last.result_message ?? "o caixa não conseguiu";
  return `${asked}: não deu certo — ${reason}${last.result_detail ? ` (${last.result_detail})` : ""}.`;
}

export function NfceResendSection({ saleId, info }: { saleId: string; info: NfceResendInfo }) {
  const [state, action, pending] = useActionState<NfceResendState, FormData>(requestNfceResend, {});
  if (!info.can_request && !info.last) return null;
  return (
    <div className={styles.stack} id="nfce-reenvio">
      {info.last && <p className={info.last.status === "failed" ? styles.warning : styles.hint}>{lastText(info.last)}</p>}
      {info.can_request && (
        <form action={action}>
          <input type="hidden" name="id" value={saleId} />
          <button type="submit" disabled={pending}>
            {pending ? "Pedindo..." : "Pedir ao caixa reenviar a nota"}
          </button>
        </form>
      )}
      <ErrorNotice error={state.error} />
    </div>
  );
}
