"use client";

import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { setUsesPmc } from "./actions";

/**
 * "Respeita PMC" do produto nas telas de preço. Ligado, o preço acima do PMC da filial é recusado ao
 * salvar; desligado, só aparece o aviso. Grava na hora, sem o resto da tela (fica fora dos formulários).
 */
export function UsesPmcToggle({
  productId,
  initial,
  disabled = false,
  back,
  label = "Respeita PMC",
  compact = false,
}: {
  productId: string;
  initial: boolean;
  disabled?: boolean;
  /** Para onde voltar se a sessão expirar. */
  back: string;
  label?: string;
  /** Na tabela: sem a explicação ao lado. */
  compact?: boolean;
}) {
  const [checked, setChecked] = useState(initial);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();
  const change = (next: boolean) => {
    setChecked(next);
    setError(undefined);
    startTransition(async () => {
      const result = await setUsesPmc(productId, next, back);
      if (result.error) {
        setChecked(!next);
        setError(result.error);
      }
    });
  };
  return (
    <>
      <label className={styles.check} title="Ligado, o preço acima do PMC é recusado ao salvar">
        <input
          type="checkbox"
          checked={checked}
          disabled={disabled || pending}
          onChange={(event) => change(event.target.checked)}
        />
        {label}
        {pending && " (gravando...)"}
      </label>
      {!compact && (
        <small>
          {checked
            ? "Ligado: o preço acima do PMC da filial é recusado ao salvar."
            : "Desligado: o preço acima do PMC só aparece como aviso."}
        </small>
      )}
      <ErrorNotice error={error} />
    </>
  );
}
