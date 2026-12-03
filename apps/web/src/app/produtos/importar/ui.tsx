"use client";

import { useRef, useState } from "react";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { importProducts, type ImportResult, type ImportState } from "./actions";

const count = (value: number) => value.toLocaleString("pt-BR");

/** Linhas por envio: cada parte leva poucos segundos e a tela mostra o andamento. */
const PART = 4000;

/** O Excel salva CSV em UTF-8 ou no padrão antigo do Windows: lê o primeiro que servir. */
function decode(bytes: ArrayBuffer): string {
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return new TextDecoder("windows-1252").decode(bytes);
  }
}

export function ImportForm() {
  const input = useRef<HTMLInputElement>(null);
  const [state, setState] = useState<ImportState>({});
  const [checked, setChecked] = useState(false);
  const [running, setRunning] = useState<"preview" | "apply" | null>(null);
  const [progress, setProgress] = useState<{ done: number; total: number } | null>(null);

  // Envio à mão (sem o action do formulário): a planilha continua no campo entre conferir e importar,
  // e vai em partes, com o cabeçalho repetido em cada uma.
  const send = async (mode: "preview" | "apply") => {
    const file = input.current?.files?.[0];
    if (!file) {
      input.current?.reportValidity();
      return;
    }
    setRunning(mode);
    setState({});
    const lines = decode(await file.arrayBuffer()).replace(/^\uFEFF/, "").split(/\r\n|\n|\r/);
    const first = lines.findIndex((line) => line.trim() !== "");
    const total = lines.filter((line) => line.trim() !== "").length;
    const sum: ImportResult = { applied: mode === "apply", header: false, total: 0, created: 0, updated: 0, unchanged: 0, failed: 0, errors: [] };
    let next: ImportState = {};
    let header = false;
    setProgress({ done: 0, total });
    for (let start = Math.max(first, 0); start < lines.length; start += PART) {
      const part = lines.slice(start, start + PART);
      if (part.every((line) => line.trim() === "")) continue;
      const repeat: boolean = header && start > first;
      const answer: ImportState = await importProducts((repeat ? `${lines[first]}\n` : "") + part.join("\n"), mode).catch(
        (): ImportState => ({
          error: { code: "FA001", message: "Sistema indisponível no momento.", action: "Aguarde alguns instantes e tente novamente.", retryable: true, traceId: null },
        }),
      );
      if (!answer.result) {
        next = { error: answer.error };
        break;
      }
      if (start === first) header = answer.result.header;
      // A linha do erro é a da parte enviada: volta para a linha do arquivo.
      const offset = start - (repeat ? 1 : 0);
      sum.total += answer.result.total;
      sum.created += answer.result.created;
      sum.updated += answer.result.updated;
      sum.unchanged += answer.result.unchanged;
      sum.failed += answer.result.failed;
      for (const error of answer.result.errors) {
        if (sum.errors.length < 500) sum.errors.push({ ...error, line: error.line + offset });
      }
      setProgress({ done: sum.total, total: header ? total - 1 : total });
    }
    if (first < 0) {
      next = { error: { code: "FA005", message: "A planilha está vazia.", action: "Confira o arquivo e envie de novo.", retryable: false, traceId: null } };
    }
    setState(sum.total > 0 ? { ...next, result: sum } : next);
    setChecked(mode === "preview" && !next.error && sum.total > 0);
    setRunning(null);
    setProgress(null);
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
          {progress && progress.total > 0
            ? `${running === "apply" ? "Importando" : "Conferindo"}: ${count(progress.done)} de ${count(progress.total)} linha(s). `
            : "Lendo a planilha. "}
          Planilhas grandes levam alguns minutos. Não feche esta tela.
        </p>
      )}
      <ErrorNotice error={state.error} />

      {result && running === null && (
        <div role="status">
          {state.error && (
            <p className={styles.warning}>
              {result.applied
                ? "A importação parou no meio. O que está abaixo já foi gravado; envie a planilha de novo para continuar (nada duplica)."
                : "A conferência parou no meio. O resultado abaixo é só da parte lida."}
            </p>
          )}
          <p className={result.applied && !state.error ? styles.success : undefined}>
            <strong>
              {state.error ? "Resultado parcial." : result.applied ? "Importação concluída." : "Conferência (nada foi gravado ainda)."}
            </strong>{" "}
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
