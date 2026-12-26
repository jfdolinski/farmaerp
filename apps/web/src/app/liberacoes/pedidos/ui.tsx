"use client";

import { useRouter } from "next/navigation";
import { useActionState, useEffect, useState } from "react";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { answerRequest, type AnswerState } from "./actions";
import { ReasonInput } from "../../shell/reason-input";

/** Busca os pedidos de novo a cada 5 segundos, enquanto a tela está aberta e visível. */
export function AutoRefresh() {
  const router = useRouter();
  useEffect(() => {
    const timer = setInterval(() => {
      // Com o campo de senha ou de motivo em uso, não atualiza: a pessoa está respondendo.
      const active = document.activeElement;
      const typing = active instanceof HTMLInputElement || active instanceof HTMLTextAreaElement;
      if (document.visibilityState === "visible" && !typing) router.refresh();
    }, 5000);
    return () => clearInterval(timer);
  }, [router]);
  return null;
}

/** Tempo que falta para o pedido vencer, atualizado a cada segundo. */
export function TimeLeft({ expiresAt }: { expiresAt: string }) {
  const [left, setLeft] = useState<number | null>(null);
  useEffect(() => {
    const tick = () => setLeft(Math.max(0, Math.round((new Date(expiresAt).getTime() - Date.now()) / 1000)));
    tick();
    const timer = setInterval(tick, 1000);
    return () => clearInterval(timer);
  }, [expiresAt]);
  if (left === null) return null;
  if (left === 0) return <small className={styles.warning}>vencido</small>;
  return (
    <small>
      vence em {Math.floor(left / 60)}:{String(left % 60).padStart(2, "0")}
    </small>
  );
}

/** Responder ao pedido: senha de quem responde, motivo (obrigatório para recusar) e a decisão. */
export function AnswerForm({ id, coversLimit }: { id: string; coversLimit: boolean }) {
  const [state, action, pending] = useActionState<AnswerState, FormData>(answerRequest, {});
  return (
    <form action={action} className={styles.rowForm}>
      <input type="hidden" name="id" value={id} />
      <label>
        Sua senha
        <input type="password" name="password" required maxLength={200} autoComplete="current-password" />
      </label>
      <label>
        Motivo (para recusar)
        <ReasonInput place="release.deny" />
      </label>
      <button type="submit" name="decision" value="approve" disabled={pending || !coversLimit}>
        Liberar
      </button>
      <button type="submit" name="decision" value="deny" disabled={pending}>
        Recusar
      </button>
      {!coversLimit && <small className={styles.warning}>O seu limite não cobre este valor: você só pode recusar.</small>}
      <ErrorNotice error={state.error} />
    </form>
  );
}
