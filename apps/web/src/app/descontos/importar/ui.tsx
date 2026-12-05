"use client";

import { useRef, useState } from "react";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { importPromotions, type PromotionImportState } from "./actions";

const count = (value: number) => value.toLocaleString("pt-BR");

/** O Excel salva CSV em UTF-8 ou no padrão antigo do Windows: lê o primeiro que servir. */
function decode(bytes: ArrayBuffer): string {
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return new TextDecoder("windows-1252").decode(bytes);
  }
}

/** Planilha de promoções: escolher onde vale, conferir e importar. */
export function PromotionImportForm({ branches }: { branches: { id: string; name: string }[] }) {
  const input = useRef<HTMLInputElement>(null);
  const [branchId, setBranchId] = useState("");
  const [state, setState] = useState<PromotionImportState>({});
  const [checked, setChecked] = useState(false);
  const [running, setRunning] = useState<"preview" | "apply" | null>(null);

  const reset = () => {
    setChecked(false);
    setState({});
  };

  const send = async (mode: "preview" | "apply") => {
    const file = input.current?.files?.[0];
    if (!file) {
      input.current?.reportValidity();
      return;
    }
    setRunning(mode);
    setState({});
    const csv = decode(await file.arrayBuffer());
    const answer: PromotionImportState = csv.trim()
      ? await importPromotions(csv, mode, branchId).catch(
          (): PromotionImportState => ({
            error: { code: "FA001", message: "Sistema indisponível no momento.", action: "Aguarde alguns instantes e tente novamente.", retryable: true, traceId: null },
          }),
        )
      : { error: { code: "FA005", message: "A planilha está vazia.", action: "Confira o arquivo e envie de novo.", retryable: false, traceId: null } };
    setState(answer);
    setChecked(mode === "preview" && !!answer.result);
    setRunning(null);
  };

  const result = state.result;
  const willWrite = result ? result.created + result.replaced : 0;
  const where = branchId ? (branches.find((branch) => branch.id === branchId)?.name ?? "a filial") : "a rede inteira";

  return (
    <div className={styles.stack}>
      <div className={styles.inline}>
        <label>
          Vale para
          <select
            value={branchId}
            disabled={running !== null}
            onChange={(event) => {
              setBranchId(event.target.value);
              reset();
            }}
          >
            <option value="">Todas as filiais</option>
            {branches.map((branch) => (
              <option key={branch.id} value={branch.id}>
                {branch.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Planilha (.csv)
          <input ref={input} type="file" accept=".csv,text/csv,text/plain" required disabled={running !== null} onChange={reset} />
        </label>
        <button type="button" disabled={running !== null} onClick={() => send("preview")}>
          {running === "preview" ? "Conferindo..." : "Conferir planilha"}
        </button>
        {checked && willWrite > 0 && (
          <button type="button" disabled={running !== null} onClick={() => send("apply")}>
            {running === "apply" ? "Importando..." : `Importar ${count(willWrite)} promoção(ões)`}
          </button>
        )}
      </div>
      <ErrorNotice error={state.error} />

      {result && running === null && (
        <div role="status" className={styles.stack}>
          <p className={result.applied ? styles.success : undefined}>
            <strong>{result.applied ? "Importação concluída." : "Conferência (nada foi gravado ainda)."}</strong>{" "}
            {count(result.total)} linha(s) para {where}: {count(result.created)} {result.applied ? "nova(s)" : "a criar"},{" "}
            {count(result.replaced)} {result.applied ? "substituíram" : "vão substituir"} a promoção anterior do produto,{" "}
            {count(result.unchanged)} já estava(m) igual(is)
            {result.failed > 0 ? ` e ${count(result.failed)} com erro` : ""}.
          </p>
          {!result.applied && willWrite === 0 && result.failed === 0 && (
            <p className={styles.hint}>As promoções da planilha já estão cadastradas. Não há o que importar.</p>
          )}
          {result.warnings.length > 0 && (
            <>
              <p className={styles.warning}>
                Estas promoções {result.applied ? "entraram" : "vão entrar"}, mas o valor delas é igual ou maior que o preço
                atual do produto: hoje não dão desconto.
              </p>
              <LineTable rows={result.warnings.map((row) => ({ ...row, reason: "Sem desconto pelo preço atual" }))} />
            </>
          )}
          {result.failed > 0 && (
            <>
              <p className={styles.warning}>
                {result.applied
                  ? "As linhas abaixo não entraram. Corrija na planilha e envie de novo: as que já entraram não duplicam."
                  : "As linhas abaixo não vão entrar. Corrija na planilha ou importe assim mesmo e acerte depois."}
                {result.failed > result.errors.length && ` Mostrando as primeiras ${count(result.errors.length)}.`}
              </p>
              <LineTable
                rows={result.errors.map((row) => ({
                  ...row,
                  reason: `${row.message}${row.field ? ` (${row.field})` : ""}`,
                  code: row.code,
                }))}
              />
            </>
          )}
        </div>
      )}
    </div>
  );
}

function LineTable({ rows }: { rows: { line: number; barcode: string | null; name: string | null; reason: string; code?: string }[] }) {
  return (
    <div className={styles.tableWrap}>
      <table>
        <thead>
          <tr>
            <th>Linha</th>
            <th>Código de barras</th>
            <th>Produto (planilha)</th>
            <th>Motivo</th>
          </tr>
        </thead>
        <tbody>
          {rows.map((row) => (
            <tr key={row.line}>
              <td>{row.line}</td>
              <td>{row.barcode || "—"}</td>
              <td>{row.name || "—"}</td>
              <td>
                {row.reason} {row.code && <small>{row.code}</small>}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
