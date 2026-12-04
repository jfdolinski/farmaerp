"use client";

import { useActionState, useEffect, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { createPhoneLink, type LinkState } from "./actions";

/** K7QM2XRP → K7QM-2XRP, mais fácil de ler e digitar. */
const spaced = (code: string) => `${code.slice(0, 4)}-${code.slice(4)}`;

/** Segundos que faltam para o código vencer, atualizados a cada segundo. */
function useSecondsLeft(expiresAt: string | undefined): number {
  const [left, setLeft] = useState(0);
  useEffect(() => {
    if (!expiresAt) return;
    const tick = () => setLeft(Math.max(0, Math.round((new Date(expiresAt).getTime() - Date.now()) / 1000)));
    tick();
    const timer = setInterval(tick, 1000);
    return () => clearInterval(timer);
  }, [expiresAt]);
  return left;
}

/** Gera o código de vínculo do Suri Equipe e mostra o QR Code até ele vencer. */
export function LinkPhone() {
  const [state, action, pending] = useActionState<LinkState>(createPhoneLink, {});
  const left = useSecondsLeft(state.link?.expiresAt);
  const valid = !!state.link && left > 0;

  return (
    <form action={action} className={styles.stack}>
      {valid && state.link && (
        <>
          {/* eslint-disable-next-line @next/next/no-img-element -- imagem gerada na hora, sem arquivo para otimizar */}
          <img src={state.link.qr} width={220} height={220} alt="Código QR para vincular o celular à sua conta" />
          <p>
            Código para digitar no app, se a câmera não abrir: <strong>{spaced(state.link.code)}</strong>
          </p>
          <p className={styles.hint} role="status">
            Vale por mais {Math.floor(left / 60)}:{String(left % 60).padStart(2, "0")}.
          </p>
        </>
      )}
      {state.link && !valid && left === 0 && (
        <p className={styles.warning} role="status">
          O código venceu. Gere outro.
        </p>
      )}
      <ErrorNotice error={state.error} />
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Gerando..." : state.link ? "Gerar outro código" : "Vincular o meu celular"}
        </button>
      </div>
    </form>
  );
}
