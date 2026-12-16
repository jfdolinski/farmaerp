"use client";

import { useRef, useState } from "react";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import {
  type Choice,
  type CreditImportState,
  type CustomerOption,
  type ImportCustomer,
  runCreditImport,
  searchCustomers,
} from "./actions";

const money = (value: number) =>
  Number(value).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const count = (value: number) => Number(value).toLocaleString("pt-BR");
const day = (value: string) =>
  new Date(value).toLocaleDateString("pt-BR", {
    timeZone: "America/Sao_Paulo",
  });

/** O sistema anterior pode salvar em UTF-8 ou no padrão antigo do Windows: lê o primeiro que servir. */
function decode(bytes: ArrayBuffer): string {
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch {
    return new TextDecoder("windows-1252").decode(bytes);
  }
}

const STATUS: Record<ImportCustomer["status"], string> = {
  linked: "Ligado na importação anterior",
  found: "Achado pelo CPF",
  created: "Será cadastrado",
  chosen: "Escolhido",
  choose: "Escolha o cliente",
};

const UNAVAILABLE = {
  code: "FA001",
  message: "Sistema indisponível no momento.",
  action: "Aguarde alguns instantes e tente novamente.",
  retryable: true,
  traceId: null,
};

/**
 * Arquivo do crediário: prévia (com o quadro dos clientes), escolha dos que vieram sem CPF e
 * importação. As escolhas valem para a prévia seguinte e para a importação.
 */
export function CreditImportForm() {
  const input = useRef<HTMLInputElement>(null);
  const [csv, setCsv] = useState<string | null>(null);
  const [choices, setChoices] = useState<Record<string, Choice>>({});
  const [state, setState] = useState<CreditImportState>({});
  const [running, setRunning] = useState<"preview" | "apply" | null>(null);

  const run = async (
    mode: "preview" | "apply",
    text = csv,
    picked = choices,
  ) => {
    if (!text) return;
    setRunning(mode);
    const answer = await runCreditImport(text, picked, mode).catch(
      (): CreditImportState => ({ error: UNAVAILABLE }),
    );
    // Depois de importar, a prévia seguinte mostra tudo como já importado.
    setState(
      answer.error && state.result && mode === "preview"
        ? { ...state, error: answer.error }
        : answer,
    );
    setRunning(null);
  };

  const load = async () => {
    const file = input.current?.files?.[0];
    if (!file) {
      input.current?.reportValidity();
      return;
    }
    const text = decode(await file.arrayBuffer());
    setCsv(text);
    setChoices({});
    setState({});
    await run("preview", text, {});
  };

  const choose = async (code: string, choice: Choice | null) => {
    const next = { ...choices };
    if (choice) next[code] = choice;
    else delete next[code];
    setChoices(next);
    await run("preview", csv, next);
  };

  const result = state.result;
  return (
    <div className={styles.stack}>
      <div className={styles.inline}>
        <label>
          Arquivo (CSV)
          <input
            ref={input}
            type="file"
            accept=".csv,text/csv,text/plain"
            required
            onChange={() => setCsv(null)}
          />
        </label>
        <button type="button" onClick={load} disabled={running !== null}>
          {running === "preview" && !result ? "Conferindo..." : "Conferir"}
        </button>
      </div>
      {state.error && <ErrorNotice error={state.error} />}

      {result && (
        <>
          {result.applied ? (
            <p className={styles.success} role="status">
              Importado na {result.branch_name}: {count(result.notes_new)}{" "}
              nota(s), {money(result.amount_new)}.{" "}
              {result.customers_created > 0 &&
                `${count(result.customers_created)} cliente(s) cadastrado(s). `}
              {result.accounts_opened > 0 &&
                `${count(result.accounts_opened)} crediário(s) aberto(s) com limite zero: defina o limite na ficha do cliente.`}
            </p>
          ) : (
            <p className={styles.hint}>
              Filial {result.branch_name}: {count(result.lines)} linhas,{" "}
              {count(result.notes)} notas emitidas de {day(result.issued_from)}{" "}
              a {day(result.issued_to)}, {money(result.amount_total)} no total.{" "}
              {result.notes_existing > 0 &&
                `${count(result.notes_existing)} nota(s) já importada(s) ficam como estão. `}
              {result.notes_new > 0
                ? `Vão entrar ${count(result.notes_new)} nota(s), ${money(result.amount_new)}.`
                : result.unresolved === 0 && "Nada novo para importar."}
            </p>
          )}

          {result.unknown_products > 0 && (
            <p className={styles.warning} role="status">
              {count(result.unknown_products)} código(s) de produto não estão no
              cadastro e entram como &quot;Produto do sistema anterior&quot;:{" "}
              {result.unknown_product_codes.join(", ")}
              {result.unknown_products > result.unknown_product_codes.length &&
                "..."}
              .
            </p>
          )}

          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Cliente no arquivo</th>
                  <th>CPF no arquivo</th>
                  <th>Notas</th>
                  <th>Valor</th>
                  <th>Situação</th>
                  <th>Cliente aqui</th>
                </tr>
              </thead>
              <tbody>
                {result.customers.map((customer) => (
                  <CustomerRow
                    key={customer.customer_code}
                    customer={customer}
                    choice={choices[customer.customer_code] ?? null}
                    disabled={running !== null || result.applied}
                    onChoose={(choice) =>
                      choose(customer.customer_code, choice)
                    }
                  />
                ))}
              </tbody>
            </table>
          </div>

          {!result.applied && (
            <div className={styles.actions}>
              <button
                type="button"
                onClick={() => run("apply")}
                disabled={
                  running !== null ||
                  result.unresolved > 0 ||
                  result.notes_new === 0
                }
              >
                {running === "apply"
                  ? "Importando..."
                  : `Importar ${count(result.notes_new)} nota(s)`}
              </button>
              {result.unresolved > 0 && (
                <span className={styles.hint}>
                  Escolha o cliente das linhas marcadas para liberar a
                  importação.
                </span>
              )}
            </div>
          )}
        </>
      )}
    </div>
  );
}

function CustomerRow({
  customer,
  choice,
  disabled,
  onChoose,
}: {
  customer: ImportCustomer;
  choice: Choice | null;
  disabled: boolean;
  onChoose: (choice: Choice | null) => void;
}) {
  const [editing, setEditing] = useState(false);
  const needs = customer.status === "choose";
  return (
    <tr>
      <td>{customer.name}</td>
      <td>
        {customer.document ?? (customer.document_valid ? "" : "Sem CPF válido")}
      </td>
      <td>{count(customer.notes)}</td>
      <td>{money(customer.amount)}</td>
      <td>
        <span className={`${styles.badge} ${needs ? styles.warning : ""}`}>
          {STATUS[customer.status]}
        </span>
      </td>
      <td>
        {customer.customer_id && !editing && (
          <>
            {customer.customer_name}
            {customer.customer_document && (
              <small> · {customer.customer_document}</small>
            )}{" "}
          </>
        )}
        {(needs || editing) && !disabled ? (
          <ChoicePicker
            onPick={(picked) => {
              setEditing(false);
              onChoose(picked);
            }}
          />
        ) : (
          !disabled && (
            <span className={styles.inline}>
              <button type="button" onClick={() => setEditing(true)}>
                Trocar
              </button>
              {choice && (
                <button type="button" onClick={() => onChoose(null)}>
                  Desfazer escolha
                </button>
              )}
            </span>
          )
        )}
      </td>
    </tr>
  );
}

/** Busca um cliente cadastrado pelo nome, CPF ou código, ou usa o CPF/CNPJ digitado para cadastrar. */
function ChoicePicker({ onPick }: { onPick: (choice: Choice) => void }) {
  const [query, setQuery] = useState("");
  const [options, setOptions] = useState<CustomerOption[] | null>(null);
  const [searching, setSearching] = useState(false);
  const digits = query.replace(/\D/g, "");
  const looksLikeDocument =
    /^[\d.\s/-]+$/.test(query.trim()) &&
    (digits.length === 11 || digits.length === 14);

  const search = async () => {
    setSearching(true);
    setOptions(await searchCustomers(query).catch(() => []));
    setSearching(false);
  };

  return (
    <div className={styles.stack}>
      <span className={styles.inline}>
        <input
          value={query}
          onChange={(event) => setQuery(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter") {
              event.preventDefault();
              void search();
            }
          }}
          placeholder="Nome, CPF ou CNPJ"
          aria-label="Buscar cliente"
          size={22}
        />
        <button
          type="button"
          onClick={search}
          disabled={searching || query.trim().length < 2}
        >
          {searching ? "Buscando..." : "Buscar"}
        </button>
        {looksLikeDocument && (
          <button type="button" onClick={() => onPick({ document: digits })}>
            Usar este CPF/CNPJ
          </button>
        )}
      </span>
      {options && options.length === 0 && (
        <small>
          Nenhum cliente encontrado. Digite o CPF/CNPJ para cadastrar.
        </small>
      )}
      {options && options.length > 0 && (
        <ul className={styles.bullets}>
          {options.map((option) => (
            <li key={option.id}>
              <button
                type="button"
                onClick={() =>
                  onPick({ customerId: option.id, label: option.name })
                }
              >
                {option.name}
                {option.document_masked && ` · ${option.document_masked}`}
                {option.city && ` · ${option.city}`}
              </button>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}
