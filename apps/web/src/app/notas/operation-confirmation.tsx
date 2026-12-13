"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { dateText, dateTimeText } from "./format";
import { confirmOperation, OperationConfirmationState } from "./operation-confirmation-actions";

export interface OperationConfirmation {
  status: "queued" | "confirmed" | "refused" | null;
  auto: boolean;
  requested_at: string | null;
  requested_by_name: string | null;
  attempts: number;
  message: string | null;
  protocol: string | null;
  confirmed_at: string | null;
  blocker: "cancelled" | "operation" | "checkin" | "deadline" | null;
  deadline: string;
  auto_enabled: boolean;
  has_certificate: boolean;
  can_confirm: boolean;
}

const BLOCKERS: Record<NonNullable<OperationConfirmation["blocker"]>, string> = {
  checkin: "A confirmação só pode ser enviada depois da conferência (check-in) da mercadoria.",
  cancelled: "Esta nota foi cancelada pelo fornecedor ou descartada: a operação não é confirmada.",
  operation: "Só notas de compra têm a operação confirmada.",
  deadline: "Passou o prazo de 180 dias da autorização para confirmar a operação desta nota.",
};

/** Etapa da entrada depois da conferência: a Confirmação da Operação na Sefaz. */
export function OperationConfirmationSection({ invoiceId, confirmation }: { invoiceId: string; confirmation: OperationConfirmation }) {
  const [state, action, pending] = useActionState<OperationConfirmationState, FormData>(confirmOperation, {});
  const who = confirmation.auto ? "pelo sistema" : confirmation.requested_by_name ? `por ${confirmation.requested_by_name}` : "";
  return (
    <section className={styles.card}>
      <h2>Confirmação da operação</h2>
      <p className={styles.hint}>
        Informa à Sefaz, em nome da empresa, que a mercadoria chegou e a compra aconteceu. É diferente da ciência, que só
        libera o XML da nota.
      </p>

      {confirmation.status === "confirmed" && (
        <p>
          <span className={`${styles.badge} ${styles.active}`}>Confirmada</span>{" "}
          {confirmation.confirmed_at && `em ${dateTimeText(confirmation.confirmed_at)}`} {who}
          {confirmation.protocol && <small>Protocolo da Sefaz: {confirmation.protocol}</small>}
        </p>
      )}

      {confirmation.status === "queued" && (
        <>
          <p>
            <span className={`${styles.badge} ${styles.pending}`}>Aguardando envio</span>{" "}
            {confirmation.auto ? "O sistema envia sozinho em alguns minutos." : `Pedida ${who}. O sistema tenta de novo sozinho.`}
          </p>
          {confirmation.message && <p className={styles.warning}>Última resposta da Sefaz: {confirmation.message}</p>}
          {!confirmation.has_certificate && (
            <p className={styles.warning}>A filial está sem certificado digital válido: o envio espera o certificado.</p>
          )}
        </>
      )}

      {confirmation.status === "refused" && (
        <p className={styles.warning}>
          <span className={`${styles.badge} ${styles.offline}`}>Recusada pela Sefaz</span>{" "}
          {confirmation.message ?? "A Sefaz não informou o motivo."}
        </p>
      )}

      {confirmation.status === null && !confirmation.blocker && (
        <p>
          <span className={`${styles.badge} ${styles.pending}`}>Não enviada</span>{" "}
          {confirmation.auto_enabled
            ? "Esta nota foi conferida antes de a confirmação automática ser ligada: confirme pelo botão."
            : "A confirmação automática está desligada nesta filial: confirme pelo botão."}
        </p>
      )}

      {confirmation.blocker && <p className={styles.warning}>{BLOCKERS[confirmation.blocker]}</p>}
      {confirmation.status !== "confirmed" && !confirmation.blocker && (
        <p className={styles.hint}>Prazo para confirmar: até {dateText(confirmation.deadline)}.</p>
      )}

      {confirmation.can_confirm && (
        <form
          action={action}
          onSubmit={(event) => {
            if (
              !window.confirm(
                "Confirmar a operação desta nota? O sistema vai informar à Sefaz, em nome da empresa, que a mercadoria foi recebida.",
              )
            ) {
              event.preventDefault();
            }
          }}
        >
          <input type="hidden" name="id" value={invoiceId} />
          <button type="submit" disabled={pending || !confirmation.has_certificate}>
            {pending ? "Enviando à Sefaz..." : confirmation.status ? "Enviar de novo" : "Confirmar a operação"}
          </button>
        </form>
      )}
      {confirmation.can_confirm && !confirmation.has_certificate && confirmation.status !== "queued" && (
        <p className={styles.warning}>A filial está sem certificado digital válido. Cadastre o certificado em Fiscal.</p>
      )}
      <ErrorNotice error={state.error} />
      {state.done && (
        <p className={styles.success} role="status">
          Operação confirmada na Sefaz.
        </p>
      )}
    </section>
  );
}
