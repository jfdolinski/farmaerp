"use client";

import { useRef, useState } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { readPaymentCode } from "./actions";
import { codeText, type PaymentCode, usedText } from "./payment-code";

/**
 * Campo do código de barras: aceita o leitor (que manda Enter no fim) ou a linha digitável, confere
 * na API e avisa se o boleto já está em outro título. [onRead] recebe o que o código traz, uma vez por leitura.
 */
export function PaymentCodeField({
  label,
  value,
  onChange,
  onRead,
  autoFocus = false,
  compact = false,
}: {
  label: string;
  value: string;
  onChange: (value: string) => void;
  onRead: (code: PaymentCode) => void;
  autoFocus?: boolean;
  /** Na lista das parcelas: campo menor e sem a frase do que foi lido. */
  compact?: boolean;
}) {
  const [reading, setReading] = useState(false);
  const [error, setError] = useState<ApiError>();
  const [code, setCode] = useState<PaymentCode | null>(null);
  // O último lido: sair do campo depois do Enter não lê de novo.
  const last = useRef("");

  const read = async (raw: string) => {
    const text = raw.trim();
    if (text === last.current) return;
    last.current = text;
    setError(undefined);
    setCode(null);
    if (text === "") return;
    setReading(true);
    const result = await readPaymentCode(text);
    setReading(false);
    // Outro código foi lido enquanto este era conferido.
    if (last.current !== text) return;
    if (result.error) {
      setError(result.error);
      return;
    }
    if (!result.code) return;
    setCode(result.code);
    last.current = result.code.line;
    onChange(result.code.line);
    onRead(result.code);
  };
  const used = code && usedText(code);

  return (
    <div className={styles.stack}>
      <label>
        {!compact && label}
        <input
          aria-label={compact ? label : undefined}
          value={value}
          inputMode="numeric"
          autoComplete="off"
          autoFocus={autoFocus}
          maxLength={80}
          size={compact ? 32 : 58}
          placeholder={compact ? "Opcional" : "Passe o leitor ou digite os números do boleto"}
          onChange={(event) => onChange(event.target.value)}
          onBlur={(event) => void read(event.target.value)}
          onKeyDown={(event) => {
            if (event.key !== "Enter") return;
            // O leitor manda Enter no fim: confere o código em vez de enviar o formulário.
            event.preventDefault();
            void read(event.currentTarget.value);
          }}
        />
      </label>
      {reading && <span className={styles.hint}>Conferindo o código...</span>}
      {error && <ErrorNotice error={error} />}
      {code && !compact && <span className={styles.hint}>{codeText(code)}</span>}
      {used && (
        <span className={styles.warning} role="alert">
          {used}
        </span>
      )}
    </div>
  );
}
