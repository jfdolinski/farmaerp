"use client";

import { useRef, useState, useTransition } from "react";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { importProducts, type ImportState } from "./actions";

const count = (value: number) => value.toLocaleString("pt-BR");

export function ImportForm() {
  const input = useRef<HTMLInputElement>(null);
  const [state, setState] = useState<ImportState>({});
  const [checked, setChecked] = useState(false);
  const [running, setRunning] = useState<"preview" | "apply" | null>(null);
  const [, startTransition] = useTransition();

  // Envio à mão (sem o action do formulário) para a planilha escolhida continuar no campo entre
  // conferir e importar.
  const send = (mode: "preview" | "apply") => {
    const file = input.current?.files?.[0];
    if (!file) {
      input.current?.reportValidity();
      return;
    }
    const form = new FormData();
    form.set("file", file);
    form.set("mode", mode);
    setRunning(mode);
    startTransition(async () => {
      const next = await importProducts(form);
      setState(next);
      setChecked(mode === "preview" && Boolean(next.result));
      setRunning(null);
    });
  };

  const result = state.result;
  const willWrite = result ? result.created + result.updated : 0;

  return (
    <div className={styles.stack}>
      <div className={styles.inline}>
        <label>
          Planilha (.csv)
          <input
            ref={input}
            type="file"
            accept=".csv,text/csv,text/plain"
            required
            disabled={running !== null}
            onChange={() => {
              setChecked(false);
              setState({});
            }}
          />
        </label>
        <button type="button" disabled={running !== null} onClick={() => send("preview")}>
          {running === "preview" ? "Conferindo..." : "Conferir planilha"}
        </button>
        {checked && willWrite > 0 && (
          <button type="button" disabled={running !== null} onClick={() => send("apply")}>
            {running === "apply" ? "Importando..." : `Importar ${count(willWrite)} produto(s)`}
          </button>
        )}
      </div>
      {running !== null && (
        <p className={styles.hint} role="status">
          Planilhas grandes levam alguns minutos. Não feche esta tela.
        </p>
      )}
      <ErrorNotice error={state.error} />

      {result && running === null && (
        <div role="status">
          <p className={result.applied ? styles.success : undefined}>
            <strong>{result.applied ? "Importação concluída." : "Conferência (nada foi gravado ainda)."}</strong>{" "}
            {count(result.total)} linha(s): {count(result.created)} {result.applied ? "criado(s)" : "a criar"},{" "}
            {count(result.updated)} {result.applied ? "atualizado(s)" : "a atualizar"}, {count(result.unchanged)} sem
            mudança
            {result.failed > 0 ? ` e ${count(result.failed)} com erro` : ""}.
          </p>
          {!result.applied && willWrite === 0 && result.failed === 0 && (
            <p className={styles.hint}>Os produtos da planilha já estão iguais no cadastro. Não há o que importar.</p>
          )}
          {result.failed > 0 && (
            <>
              <p className={styles.warning}>
                {result.applied
                  ? "As linhas abaixo não entraram. Corrija na planilha e envie de novo: as que já entraram não duplicam."
                  : "As linhas abaixo não vão entrar. Corrija na planilha ou importe assim mesmo e acerte depois."}
                {result.failed > result.errors.length && ` Mostrando as primeiras ${count(result.errors.length)}.`}
              </p>
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Linha</th>
                      <th>Código anterior</th>
                      <th>Motivo</th>
                    </tr>
                  </thead>
                  <tbody>
                    {result.errors.map((row) => (
                      <tr key={row.line}>
                        <td>{row.line}</td>
                        <td>{row.legacyCode || "—"}</td>
                        <td>
                          {row.message}
                          {row.field ? ` (${row.field})` : ""} <small>{row.code}</small>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </>
          )}
        </div>
      )}
    </div>
  );
}
