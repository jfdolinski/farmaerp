"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import type { ApiError } from "@/lib/api";
import { lookupPrice, type PriceLookup } from "./actions";
import { discountPercent, priceParts } from "./price-parts";
import styles from "./page.module.css";

/** Tempo que o resultado fica na tela antes de ela limpar sozinha. */
const CLEAR_MS = 3000;

type View =
  | { kind: "idle" }
  | { kind: "loading" }
  | { kind: "result"; key: number; data: PriceLookup; code: string }
  | { kind: "error"; key: number; error: ApiError };

const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

/** Leitura do código de barras e o preço em destaque; a tela limpa sozinha depois de 3 segundos. */
export function PriceLookupScreen({ branchId }: { branchId: string }) {
  const [code, setCode] = useState("");
  const [view, setView] = useState<View>({ kind: "idle" });
  const input = useRef<HTMLInputElement>(null);
  const request = useRef(0);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);

  // O campo fica sempre pronto para o leitor, mesmo depois de um toque fora dele.
  useEffect(() => {
    const focus = () => input.current?.focus();
    focus();
    const interval = setInterval(focus, 1000);
    document.addEventListener("click", focus);
    return () => {
      clearInterval(interval);
      document.removeEventListener("click", focus);
    };
  }, []);
  useEffect(() => () => void (timer.current && clearTimeout(timer.current)), []);

  const show = useCallback((next: View) => {
    if (timer.current) clearTimeout(timer.current);
    setView(next);
    timer.current = setTimeout(() => setView({ kind: "idle" }), CLEAR_MS);
  }, []);

  const consult = async () => {
    const read = code.trim();
    setCode("");
    if (read === "") return;
    const current = ++request.current;
    if (timer.current) clearTimeout(timer.current);
    setView({ kind: "loading" });
    const result = await lookupPrice(branchId, read);
    // Outra leitura passou na frente: esta resposta não vale mais.
    if (current !== request.current) return;
    show(result.ok ? { kind: "result", key: current, data: result.data, code: read } : { kind: "error", key: current, error: result.error });
  };

  const data = view.kind === "result" ? view.data : null;
  const priced = data?.found && typeof data.price === "number" ? data.price : null;
  const parts = priced === null ? null : priceParts(priced);
  const percent = priced === null ? null : discountPercent(priced, data?.list_price);

  return (
    <div className={styles.stage}>
      <div className={styles.middle} aria-live="polite">
        {(view.kind === "idle" || view.kind === "loading") && (
          <h1 className={styles.prompt}>Passe o código de barras para consultar o preço</h1>
        )}
        {data?.found && (
          <>
            <p className={styles.name}>{data.name}</p>
            <p className={styles.sub}>{[data.manufacturer, data.barcode].filter(Boolean).join(" · ")}</p>
            {parts ? (
              <>
                <p className={styles.price} aria-label={money(priced ?? 0)}>
                  <span className={styles.small} aria-hidden="true">
                    R$
                  </span>
                  <span aria-hidden="true">{parts.reais}</span>
                  <span className={styles.small} aria-hidden="true">
                    ,{parts.cents}
                  </span>
                </p>
                {percent && typeof data.list_price === "number" && (
                  <p className={styles.from}>
                    De <s>{money(data.list_price)}</s>
                    <span className={styles.tag}>Desconto de {percent}%</span>
                  </p>
                )}
              </>
            ) : (
              <p className={styles.warning}>Produto sem preço nesta loja. Chame um atendente.</p>
            )}
          </>
        )}
        {data && !data.found && (
          <>
            <p className={styles.warning}>Produto não encontrado</p>
            <p className={styles.sub}>Confira o código e passe de novo, ou chame um atendente.</p>
            {view.kind === "result" && <p className={styles.read}>{view.code}</p>}
          </>
        )}
        {view.kind === "error" && (
          <>
            <p className={styles.warning}>{view.error.message}</p>
            <p className={styles.sub}>{view.error.action}</p>
            <p className={styles.reference}>Código {view.error.code}</p>
          </>
        )}
        <form
          className={styles.form}
          data-quiet={view.kind === "result" || view.kind === "error"}
          onSubmit={(event) => {
            event.preventDefault();
            void consult();
          }}
        >
          <input
            ref={input}
            className={styles.field}
            value={code}
            onChange={(event) => setCode(event.target.value.replace(/\D/g, "").slice(0, 14))}
            placeholder={view.kind === "loading" ? "Consultando..." : "Código de barras"}
            aria-label="Código de barras"
            inputMode="numeric"
            autoComplete="off"
            autoFocus
          />
        </form>
      </div>
      <div className={styles.bar} aria-hidden="true">
        {(view.kind === "result" || view.kind === "error") && <i key={view.key} style={{ animationDuration: `${CLEAR_MS}ms` }} />}
      </div>
    </div>
  );
}
