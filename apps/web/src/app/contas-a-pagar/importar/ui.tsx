"use client";

import { useRef, useState } from "react";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { type ImportRow, type PayableImportState, type RefusalReason, runPayableImport } from "./actions";

const money = (value: number) => Number(value).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const count = (value: number) => Number(value).toLocaleString("pt-BR");
const dayText = (iso: string) => `${iso.slice(8, 10)}/${iso.slice(5, 7)}/${iso.slice(0, 4)}`;
const cnpjText = (digits: string) =>
  digits.length === 14 ? `${digits.slice(0, 2)}.${digits.slice(2, 5)}.${digits.slice(5, 8)}/${digits.slice(8, 12)}-${digits.slice(12)}` : digits;

/** O sistema anterior pode salvar em UTF-8 ou no padrão antigo do Windows: lê o primeiro que servir. */
function decode(bytes: ArrayBuffer): string {
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return new TextDecoder("windows-1252").decode(bytes);
  }
}

const MODEL =
  "cnpj_fornecedor;nome_fornecedor;numero_documento;vencimento;valor;desconto;acrescimo;taxa_boleto\r\n" +
  "11.222.333/0001-81;DISTRIBUIDORA EXEMPLO LTDA;BOL-0001;25/01/2027;1.234,56;;;3,50\r\n";

const REASONS: Record<RefusalReason, string> = {
  cnpj: "CNPJ do fornecedor inválido ou em branco",
  number: "Número do documento em branco ou com mais de 60 letras",
  due_date: "Vencimento em branco ou fora do formato",
  amount: "Valor em branco, zerado ou fora do formato",
  adjustments: "Desconto, acréscimo ou taxa fora do formato, ou desconto maior que o valor",
  name: "Fornecedor novo sem nome no arquivo",
  duplicate: "Boleto repetido no arquivo (mesmo CNPJ, número e vencimento)",
};

const STATUS: Record<ImportRow["status"], string> = { new: "Entra", existing: "Já importado", refused: "Recusada" };

const UNAVAILABLE = {
  code: "FA001",
  message: "Sistema indisponível no momento.",
  action: "Aguarde alguns instantes e tente novamente.",
  retryable: true,
  traceId: null,
};

/** Arquivo de contas a pagar: escolhe a filial, confere (prévia) e importa. */
export function PayableImportForm({ branches }: { branches: { id: string; name: string }[] }) {
  const input = useRef<HTMLInputElement>(null);
  const [branch, setBranch] = useState(branches.length === 1 ? branches[0].id : "");
  const [csv, setCsv] = useState<string | null>(null);
  const [state, setState] = useState<PayableImportState>({});
  const [running, setRunning] = useState<"preview" | "apply" | null>(null);
  const [onlyRefused, setOnlyRefused] = useState(false);

  const run = async (mode: "preview" | "apply", text = csv) => {
    if (!text || !branch) return;
    setRunning(mode);
    setState(await runPayableImport(branch, text, mode).catch((): PayableImportState => ({ error: UNAVAILABLE })));
    setRunning(null);
  };

  const load = async () => {
    const file = input.current?.files?.[0];
    if (!file || !branch) {
      input.current?.form?.reportValidity();
      return;
    }
    const text = decode(await file.arrayBuffer());
    setCsv(text);
    setState({});
    setOnlyRefused(false);
    await run("preview", text);
  };

  const result = state.result;
  const shown = result ? (onlyRefused ? result.rows.filter((row) => row.status === "refused") : result.rows).slice(0, 500) : [];
  return (
    <div className={styles.stack}>
      <form className={styles.inline} onSubmit={(event) => event.preventDefault()}>
        <label>
          Filial dos boletos
          <select
            value={branch}
            required
            onChange={(event) => {
              setBranch(event.target.value);
              setState({});
            }}
          >
            <option value="">Escolha a filial</option>
            {branches.map((item) => (
              <option key={item.id} value={item.id}>
                {item.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Arquivo (CSV)
          <input
            ref={input}
            type="file"
            accept=".csv,text/csv,text/plain"
            required
            onChange={() => {
              setCsv(null);
              setState({});
            }}
          />
        </label>
        <button type="button" onClick={load} disabled={running !== null}>
          {running === "preview" ? "Conferindo..." : "Conferir"}
        </button>
        <a href={`data:text/csv;charset=utf-8,${encodeURIComponent(`\uFEFF${MODEL}`)}`} download="modelo-contas-a-pagar.csv">
          Baixar o modelo
        </a>
      </form>
      {state.error && <ErrorNotice error={state.error} />}

      {result && (
        <>
          {result.applied ? (
            <p className={styles.success} role="status">
              Importado na {result.branch_name}: {count(result.new)} boleto(s), {money(result.amount_new)}.{" "}
              {result.suppliers_new > 0 && `${count(result.suppliers_new)} fornecedor(es) cadastrado(s). `}
              {result.refused > 0 && `${count(result.refused)} linha(s) recusada(s) ficaram de fora.`}
            </p>
          ) : (
            <p className={styles.hint} role="status">
              Filial {result.branch_name}: {count(result.lines)} linha(s).{" "}
              {result.new > 0 ? `Vão entrar ${count(result.new)} boleto(s), ${money(result.amount_new)}. ` : "Nada novo para importar. "}
              {result.suppliers_new > 0 && `${count(result.suppliers_new)} fornecedor(es) serão cadastrados pelo CNPJ. `}
              {result.existing > 0 && `${count(result.existing)} já importado(s) ficam como estão. `}
            </p>
          )}
          {result.refused > 0 && (
            <p className={styles.warning} role="alert">
              {count(result.refused)} linha(s) recusada(s): corrija no arquivo e envie de novo (as que já entraram não duplicam).{" "}
              <button type="button" onClick={() => setOnlyRefused(!onlyRefused)}>
                {onlyRefused ? "Mostrar todas as linhas" : "Mostrar só as recusadas"}
              </button>
            </p>
          )}

          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Linha</th>
                  <th>CNPJ</th>
                  <th>Fornecedor</th>
                  <th>Nº do documento</th>
                  <th>Vencimento</th>
                  <th>A pagar</th>
                  <th>Situação</th>
                </tr>
              </thead>
              <tbody>
                {shown.map((row) => (
                  <tr key={row.line}>
                    <td>{row.line}</td>
                    <td>{cnpjText(row.cnpj)}</td>
                    <td>
                      {row.supplier_name ?? ""}
                      {row.supplier_new && row.status !== "refused" && <small className={styles.hint}> será cadastrado</small>}
                    </td>
                    <td>{row.number ?? ""}</td>
                    <td>{row.due_date ? dayText(row.due_date) : ""}</td>
                    <td>{row.amount_due !== null && row.status !== "refused" ? money(row.amount_due) : ""}</td>
                    <td>
                      {row.status === "refused" ? (
                        <span className={styles.warning}>Recusada: {row.reason ? REASONS[row.reason] : ""}</span>
                      ) : (
                        STATUS[row.status]
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          {(onlyRefused ? result.refused : result.rows.length) > shown.length && (
            <p className={styles.hint}>Mostrando as primeiras {count(shown.length)} linhas.</p>
          )}

          {!result.applied && (
            <div className={styles.actions}>
              <button type="button" onClick={() => run("apply")} disabled={running !== null || result.new === 0}>
                {running === "apply" ? "Importando..." : `Importar ${count(result.new)} boleto(s)`}
              </button>
            </div>
          )}
        </>
      )}
    </div>
  );
}
