"use client";

import { createContext, type ReactNode, useContext, useEffect, useMemo, useRef, useState } from "react";
import styles from "../terminais/page.module.css";
import { finishResend, resendStep } from "./actions";
import { type BatchEnd, type BatchNote, batchSummary, confirmText, END_TEXT, type NoteResult, runBatch } from "./resend-batch";

interface ResendBatch {
  running: boolean;
  /** Pergunta e começa; devolve se começou. */
  start: (notes: BatchNote[], rejected: number) => boolean;
}

const Context = createContext<ResendBatch | null>(null);

export function useResendBatch(): ResendBatch {
  const value = useContext(Context);
  if (!value) throw new Error("useResendBatch fora do ResendBatchProvider");
  return value;
}

interface Progress {
  notes: BatchNote[];
  results: NoteResult[];
  end: BatchEnd | null;
}

/**
 * Reenvio de várias notas à Sefaz, uma por vez pela rota de uma nota. Fica por fora das tabelas (avisos e
 * lista): a atualização do fim pode tirar uma delas da tela, e o resultado continua à vista.
 */
export function ResendBatchProvider({ children }: { children: ReactNode }) {
  const [progress, setProgress] = useState<Progress | null>(null);
  const [stopping, setStopping] = useState(false);
  const stop = useRef(false);
  const panel = useRef<HTMLElement>(null);
  const running = progress !== null && progress.end === null;

  // Fechar ou recarregar no meio interrompe o que falta: o navegador pergunta antes.
  useEffect(() => {
    if (!running) return;
    panel.current?.scrollIntoView({ block: "center" });
    const warn = (event: BeforeUnloadEvent) => event.preventDefault();
    window.addEventListener("beforeunload", warn);
    return () => {
      window.removeEventListener("beforeunload", warn);
      // Saiu da tela com o envio no meio: não começa mais nenhuma.
      stop.current = true;
    };
  }, [running]);

  const value = useMemo<ResendBatch>(
    () => ({
      running,
      start: (notes, rejected) => {
        if (running || notes.length === 0 || !window.confirm(confirmText(notes.length, rejected))) return false;
        stop.current = false;
        setStopping(false);
        setProgress({ notes, results: [], end: null });
        void runBatch(notes, {
          send: resendStep,
          shouldStop: () => stop.current,
          onResult: (result) => setProgress((now) => now && { ...now, results: [...now.results, result] }),
        }).then(async ({ end }) => {
          setProgress((now) => now && { ...now, end });
          // As listas só se atualizam no fim, para as linhas não mudarem durante o envio.
          await finishResend().catch(() => undefined);
        });
        return true;
      },
    }),
    [running],
  );

  return (
    <Context.Provider value={value}>
      {progress && (
        <section className={styles.card} ref={panel} aria-label="Reenvio à Sefaz">
          <h2>Reenvio à Sefaz</h2>
          {progress.end === null ? (
            <>
              <p aria-live="polite">
                Enviando {Math.min(progress.results.length + 1, progress.notes.length)} de {progress.notes.length}
                {progress.notes[progress.results.length] && `: ${progress.notes[progress.results.length].name}`}. Deixe esta
                tela aberta.
              </p>
              <progress max={progress.notes.length} value={progress.results.length} aria-label="Notas enviadas" />
              <div className={styles.inline}>
                <button
                  type="button"
                  disabled={stopping}
                  onClick={() => {
                    stop.current = true;
                    setStopping(true);
                  }}
                >
                  {stopping ? "Parando depois desta nota..." : "Parar"}
                </button>
              </div>
            </>
          ) : (
            <p className={progress.end === "done" ? styles.success : styles.warning} role="status">
              {END_TEXT[progress.end]} <strong>{batchSummary(progress.results, progress.notes.length)}</strong>
            </p>
          )}
          {progress.results.length > 0 && (
            <details open={progress.end !== null}>
              <summary>Resultado por nota</summary>
              <ul className={styles.bullets}>
                {progress.results.map((result) => (
                  <li key={result.id} className={result.outcome === "authorized" ? undefined : styles.warning}>
                    <strong>{result.name}</strong> · {result.text}
                  </li>
                ))}
              </ul>
            </details>
          )}
          {progress.end !== null && progress.results.some((result) => result.outcome === "rejected") && (
            <p className={styles.hint}>
              Recusada de novo: o mesmo XML não vai passar. Corrija o motivo (por exemplo, o cadastro do produto) e, em
              Vendas, peça ao caixa para reenviar: ele monta a nota outra vez.
            </p>
          )}
          {progress.end !== null && (
            <div className={styles.inline}>
              <button type="button" onClick={() => setProgress(null)}>
                Fechar o resultado
              </button>
            </div>
          )}
        </section>
      )}
      {children}
    </Context.Provider>
  );
}
