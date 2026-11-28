"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { dateTimeText } from "../labels";
import { type ResendState, resendSaleEmail } from "./email-actions";

export interface SaleEmailInfo {
  can_resend: boolean;
  consent: boolean;
  /** E-mail do cadastro do cliente, mascarado (j***@gmail.com). */
  address: string | null;
  enabled: boolean;
  emails: {
    id: string;
    kind: "auto" | "manual";
    status: "pending" | "sent" | "failed" | "skipped";
    skip_reason: "canceled" | "no_consent" | "no_email" | null;
    attempts: number;
    last_error: string | null;
    sent_to: string | null;
    sent_at: string | null;
    created_at: string;
    requested_by_name: string | null;
  }[];
}

const SKIP_TEXT: Record<string, string> = {
  canceled: "a nota foi cancelada antes do envio",
  no_consent: "o cliente revogou a autorização antes do envio",
  no_email: "o cliente ficou sem e-mail no cadastro",
};

function statusText(email: SaleEmailInfo["emails"][number]) {
  if (email.status === "sent") return `Enviada para ${email.sent_to} em ${dateTimeText(email.sent_at ?? email.created_at)}`;
  if (email.status === "pending") {
    return email.attempts === 0
      ? "Na fila: sai em instantes."
      : `Tentando enviar (tentativa ${email.attempts})${email.last_error ? `: ${email.last_error}` : ""}`;
  }
  if (email.status === "failed") return `Não foi enviada depois de ${email.attempts} tentativas${email.last_error ? `: ${email.last_error}` : ""}`;
  return `Não enviada: ${SKIP_TEXT[email.skip_reason ?? ""] ?? "não pôde sair"}`;
}

/** Compra enviada ao cliente por e-mail (DANFE e XML), com o reenvio para quem pode. */
export function SaleEmailSection({ saleId, info }: { saleId: string; info: SaleEmailInfo }) {
  const [state, action, pending] = useActionState<ResendState, FormData>(resendSaleEmail, {});
  const waiting = info.emails.some((email) => email.status === "pending");
  return (
    <section className={styles.card}>
      <h2>Compra por e-mail</h2>
      {info.emails.length === 0 && (
        <p className={styles.hint}>
          {!info.consent
            ? "O cliente não autorizou receber as compras por e-mail."
            : !info.address
              ? "O cliente não tem e-mail no cadastro."
              : !info.enabled
                ? "O envio das compras por e-mail está desligado nesta filial."
                : "Ainda não foi enviada (sai quando a nota for autorizada)."}
        </p>
      )}
      {info.emails.length > 0 && (
        <ul className={styles.bullets}>
          {info.emails.map((email) => (
            <li key={email.id}>
              {statusText(email)}
              <small className={styles.hint}>
                {" "}
                {email.kind === "manual" ? `reenvio pedido por ${email.requested_by_name ?? "usuário"}` : "envio automático"}
              </small>
            </li>
          ))}
        </ul>
      )}
      {info.can_resend && info.consent && info.address && info.enabled && (
        <form action={action} className={styles.inline}>
          <input type="hidden" name="id" value={saleId} />
          <button type="submit" disabled={pending || waiting}>
            {pending ? "Pedindo..." : `Reenviar para ${info.address}`}
          </button>
        </form>
      )}
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>Reenvio pedido. O e-mail sai em até um minuto.</p>}
    </section>
  );
}
