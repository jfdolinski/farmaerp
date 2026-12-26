"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { CorrectionActionState, dismissCorrection, requestCorrection, sendCorrectionWhatsapp, setCorrectionDays } from "./correction-actions";
import { ReasonInput } from "../shell/reason-input";

/** Pendência de carta de correção da nota, como a API devolve. */
export interface PurchaseCorrection {
  status: "open" | "requested" | "received" | "dismissed";
  requested_at: string | null;
  request_channel: "manual" | "email" | "whatsapp" | null;
  requested_by: string | null;
  dismissed_at: string | null;
  dismiss_reason: string | null;
  dismissed_by: string | null;
  received_at: string | null;
  overdue: boolean;
  reminder_days: number;
  due_at: string | null;
  supplier_email: string | null;
  correction_by_email: boolean;
  can_manage: boolean;
  email: { to: string; status: "pending" | "sent" | "failed" | "skipped"; attempts: number; last_error: string | null; sent_at: string | null } | null;
  text: string;
  letters: { sequence: number; protocol: string | null; registered_at: string | null; correction: string | null }[];
  lines: { item_number: number; description: string; field: "batch" | "ms"; invoice_value: string; correct_value: string }[];
}

/** O texto do pedido, para copiar e mandar ao fornecedor. */
export function CorrectionText({ text }: { text: string }) {
  const [copied, setCopied] = useState(false);
  return (
    <div className={styles.stack}>
      <textarea readOnly value={text} rows={Math.min(18, text.split("\n").length + 2)} aria-label="Texto do pedido" />
      <div className={styles.inline}>
        <button
          type="button"
          onClick={async () => {
            await navigator.clipboard.writeText(text);
            setCopied(true);
          }}
        >
          {copied ? "Texto copiado" : "Copiar o texto"}
        </button>
      </div>
    </div>
  );
}

export function RequestCorrectionButton({ invoiceId }: { invoiceId: string }) {
  const [state, action, pending] = useActionState<CorrectionActionState, FormData>(requestCorrection, {});
  return (
    <form action={action}>
      <input type="hidden" name="invoiceId" value={invoiceId} />
      <button type="submit" disabled={pending}>
        {pending ? "Salvando..." : "Já pedi ao fornecedor"}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Manda o pedido (texto curto e o PDF) para o telefone do cadastro do fornecedor. */
export function WhatsappCorrectionButton({ invoiceId }: { invoiceId: string }) {
  const [state, action, pending] = useActionState<CorrectionActionState, FormData>(sendCorrectionWhatsapp, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="invoiceId" value={invoiceId} />
      <div>
        <button type="submit" disabled={pending}>
          {pending ? "Colocando na fila..." : "Enviar por WhatsApp"}
        </button>
      </div>
      {state.done && !state.error && (
        <p className={styles.success} role="status">
          Pedido na fila do WhatsApp, com o PDF. Quando a mensagem sair, a pendência passa a pedida.
        </p>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}

export function DismissCorrectionForm({ invoiceId }: { invoiceId: string }) {
  const [state, action, pending] = useActionState<CorrectionActionState, FormData>(dismissCorrection, {});
  return (
    <details>
      <summary>Dispensar a carta de correção</summary>
      <form action={action} className={styles.stack}>
        <input type="hidden" name="invoiceId" value={invoiceId} />
        <label>
          Motivo (por exemplo, o contador disse que não precisa)
          <ReasonInput place="purchase.correction_dismiss" required size={50} />
        </label>
        <div className={styles.inline}>
          <button type="submit" disabled={pending}>
            {pending ? "Dispensando..." : "Dispensar"}
          </button>
        </div>
        <ErrorNotice error={state.error} />
      </form>
    </details>
  );
}

export function CorrectionDaysForm({ days }: { days: number }) {
  const [state, action, pending] = useActionState<CorrectionActionState, FormData>(setCorrectionDays, {});
  return (
    <form action={action} className={styles.inline}>
      <label>
        Avisar para cobrar o fornecedor depois de (dias)
        <input name="days" type="number" min={1} max={90} defaultValue={days} required size={4} />
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Salvando..." : "Salvar o prazo"}
      </button>
      {state.done && !state.error && <span className={styles.success}>Prazo salvo.</span>}
      <ErrorNotice error={state.error} />
    </form>
  );
}
