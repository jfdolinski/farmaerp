"use client";

import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { formatDecimalText, MONEY, PERCENT } from "../shell/decimal-field";
import styles from "../terminais/page.module.css";
import { removeSupplierFinance, saveSupplierFinance } from "./actions";
import { daysInput, feeText, METHOD_LABELS, optionText, parseDays, type PaymentOption } from "./terms";

export interface FinanceTerms {
  options: PaymentOption[];
  bank_fee: number | null;
}

export interface SupplierFinance {
  can_manage: boolean;
  network: FinanceTerms | null;
  exceptions: (FinanceTerms & { branch_id: string; branch_name: string; can_manage: boolean })[];
  /** Filiais sem exceção onde a pessoa pode criar uma. */
  branches: { id: string; name: string }[];
  history: (FinanceTerms & { id: string; at: string; removed: boolean; user_name: string; branch_name: string | null })[];
}

interface Row {
  key: number;
  method: string;
  days: string;
  discount: string;
}

const EMPTY: FinanceTerms = { options: [], bank_fee: null };
const decimal = (value: number) => value.toFixed(2).replace(".", ",");
const numberOf = (raw: string) => {
  const text = raw.trim();
  const normalized = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  return /^\d{1,4}(\.\d{1,2})?$/.test(normalized) ? Number(normalized) : null;
};

/** As formas negociadas e a taxa de boleto: da rede (sem branchId) ou de uma filial. */
function TermsForm({ supplierId, branchId, terms, onDone, onCancel }: { supplierId: string; branchId: string | null; terms: FinanceTerms; onDone?: () => void; onCancel?: () => void }) {
  const [rows, setRows] = useState<Row[]>(() =>
    terms.options.map((option, key) => ({
      key, method: option.method, days: daysInput(option.days), discount: option.discount_percent > 0 ? decimal(option.discount_percent) : "",
    })),
  );
  const [main, setMain] = useState(() => Math.max(0, terms.options.findIndex((option) => option.main)));
  const [nextKey, setNextKey] = useState(terms.options.length);
  const [feeMode, setFeeMode] = useState<"unset" | "none" | "value">(terms.bank_fee === null ? "unset" : terms.bank_fee === 0 ? "none" : "value");
  const [fee, setFee] = useState(terms.bank_fee ? decimal(terms.bank_fee) : "");
  const [error, setError] = useState<ApiError>();
  const [saved, setSaved] = useState(false);
  const [pending, start] = useTransition();

  const change = (key: number, patch: Partial<Row>) => {
    setSaved(false);
    setRows(rows.map((row) => (row.key === key ? { ...row, ...patch } : row)));
  };
  const badDays = (row: Row) => row.days.trim() !== "" && parseDays(row.days) === null;
  const badDiscount = (row: Row) => row.discount.trim() !== "" && (numberOf(row.discount) === null || (numberOf(row.discount) ?? 0) >= 100);
  const badFee = feeMode === "value" && !((numberOf(fee) ?? 0) > 0);
  const invalid = badFee || rows.some((row) => parseDays(row.days) === null || badDiscount(row));

  return (
    <form
      className={styles.stack}
      onSubmit={(event) => {
        event.preventDefault();
        start(async () => {
          const result = await saveSupplierFinance(supplierId, {
            branch: branchId,
            bankFee: feeMode === "unset" ? null : feeMode === "none" ? 0 : numberOf(fee),
            options: rows.map((row) => ({ method: row.method, days: parseDays(row.days) ?? [], discountPercent: numberOf(row.discount) ?? 0, main: row.key === main })),
          });
          setError(result.error);
          setSaved(result.done === true);
          if (result.done) onDone?.();
        });
      }}
    >
      {rows.length === 0 ? (
        <p className={styles.hint}>Nenhuma forma de pagamento combinada.</p>
      ) : (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Principal</th>
                <th>Forma</th>
                <th>Prazos (dias da emissão)</th>
                <th>Desconto (%)</th>
                <th />
              </tr>
            </thead>
            <tbody>
              {rows.map((row, index) => (
                <tr key={row.key}>
                  <td>
                    <input
                      type="radio"
                      name={`main-${branchId ?? "rede"}`}
                      checked={row.key === main}
                      aria-label={`Forma ${index + 1} é a principal`}
                      onChange={() => {
                        setSaved(false);
                        setMain(row.key);
                      }}
                    />
                  </td>
                  <td>
                    <select value={row.method} aria-label={`Forma de pagamento ${index + 1}`} onChange={(event) => change(row.key, { method: event.target.value })}>
                      {Object.entries(METHOD_LABELS).map(([id, label]) => (
                        <option key={id} value={id}>
                          {label}
                        </option>
                      ))}
                    </select>
                  </td>
                  <td>
                    <input
                      value={row.days}
                      required
                      size={18}
                      maxLength={120}
                      placeholder="28/35/42 ou à vista"
                      aria-label={`Prazos da forma ${index + 1}`}
                      aria-invalid={badDays(row)}
                      onChange={(event) => change(row.key, { days: event.target.value })}
                    />
                    {badDays(row) && <small className={styles.warning}>Do menor para o maior, até 365 dias</small>}
                  </td>
                  <td>
                    <input
                      value={row.discount}
                      size={7}
                      inputMode="decimal"
                      placeholder="0,00"
                      aria-label={`Desconto da forma ${index + 1}`}
                      aria-invalid={badDiscount(row)}
                      onChange={(event) => change(row.key, { discount: event.target.value })}
                      onBlur={() => row.discount !== "" && setRows(rows.map((other) => (other.key === row.key ? { ...other, discount: formatDecimalText(row.discount, PERCENT) } : other)))}
                    />
                    {badDiscount(row) && <small className={styles.warning}>Menor que 100, até 2 casas</small>}
                  </td>
                  <td>
                    <button
                      type="button"
                      aria-label={`Tirar a forma ${index + 1}`}
                      onClick={() => {
                        const left = rows.filter((other) => other.key !== row.key);
                        setSaved(false);
                        setRows(left);
                        if (row.key === main && left.length > 0) setMain(left[0].key);
                      }}
                    >
                      Tirar
                    </button>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {rows.length < 10 && (
        <div>
          <button
            type="button"
            onClick={() => {
              setSaved(false);
              if (rows.length === 0) setMain(nextKey);
              setRows([...rows, { key: nextKey, method: "boleto", days: "", discount: "" }]);
              setNextKey(nextKey + 1);
            }}
          >
            Acrescentar forma de pagamento
          </button>
        </div>
      )}
      <div className={styles.inline}>
        <label>
          Taxa de boleto
          <select
            value={feeMode}
            onChange={(event) => {
              setSaved(false);
              setFeeMode(event.target.value as typeof feeMode);
            }}
          >
            <option value="unset">Não combinada (não confere)</option>
            <option value="none">Não cobra</option>
            <option value="value">Cobra por boleto</option>
          </select>
        </label>
        {feeMode === "value" && (
          <label>
            Valor por boleto
            <input
              value={fee}
              required
              size={8}
              inputMode="decimal"
              placeholder="0,00"
              aria-invalid={badFee}
              onChange={(event) => {
                setSaved(false);
                setFee(event.target.value);
              }}
              onBlur={() => setFee(formatDecimalText(fee, MONEY))}
            />
          </label>
        )}
      </div>
      <div className={styles.inline}>
        <button type="submit" disabled={pending || invalid}>
          {pending ? "Salvando..." : branchId ? "Salvar a exceção" : "Salvar o financeiro"}
        </button>
        {onCancel && (
          <button type="button" onClick={onCancel} disabled={pending}>
            Cancelar
          </button>
        )}
      </div>
      <ErrorNotice error={error} />
      {saved && (
        <p className={styles.success} role="status">
          Salvo. Vale para as próximas notas lançadas.
        </p>
      )}
    </form>
  );
}

function TermsText({ terms }: { terms: FinanceTerms }) {
  return (
    <>
      {terms.options.length === 0
        ? "Nenhuma forma combinada"
        : terms.options.map((option, index) => (
            <span key={index} style={{ display: "block" }}>
              {optionText(option)}
              {option.main && terms.options.length > 1 && " (principal)"}
            </span>
          ))}
    </>
  );
}

function Exception({ supplierId, item }: { supplierId: string; item: SupplierFinance["exceptions"][number] }) {
  const [editing, setEditing] = useState(false);
  const [error, setError] = useState<ApiError>();
  const [pending, start] = useTransition();
  return (
    <div className={styles.device}>
      <strong>{item.branch_name}</strong>
      {editing ? (
        <TermsForm supplierId={supplierId} branchId={item.branch_id} terms={item} onDone={() => setEditing(false)} onCancel={() => setEditing(false)} />
      ) : (
        <>
          <div>
            <TermsText terms={item} />
            <span className={styles.hint}>{feeText(item.bank_fee)}</span>
          </div>
          {item.can_manage && (
            <div className={styles.inline}>
              <button type="button" onClick={() => setEditing(true)}>
                Alterar
              </button>
              <button
                type="button"
                className={styles.danger}
                disabled={pending}
                onClick={() => {
                  if (!window.confirm(`Tirar a exceção da filial ${item.branch_name}? Ela volta a seguir o combinado da rede.`)) return;
                  start(async () => setError((await removeSupplierFinance(supplierId, item.branch_id)).error));
                }}
              >
                Tirar a exceção
              </button>
            </div>
          )}
          <ErrorNotice error={error} />
        </>
      )}
    </div>
  );
}

const momentText = (iso: string) => new Date(iso).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

export function SupplierFinanceSection({ supplierId, finance }: { supplierId: string; finance: SupplierFinance }) {
  const [branch, setBranch] = useState("");
  const picked = finance.branches.find((item) => item.id === branch);
  const network = finance.network ?? EMPTY;
  return (
    <>
      <section className={styles.card}>
        <h2>Combinado com o fornecedor</h2>
        <p className={styles.hint}>
          Vale para todas as lojas. Na entrada, a nota sem parcelas no XML ganha as da forma principal, e a taxa de boleto já vem preenchida. O
          Suri compara os títulos com o combinado e avisa quando vencem antes, quando a taxa é maior ou quando o número de parcelas é outro. O
          desconto aparece só como lembrete. Os títulos já lançados não mudam.
        </p>
        {finance.can_manage ? (
          <TermsForm supplierId={supplierId} branchId={null} terms={network} />
        ) : (
          <div>
            <TermsText terms={network} />
            <span className={styles.hint}>{feeText(network.bank_fee)}</span>
          </div>
        )}
      </section>
      <section className={styles.card}>
        <h2>Exceções por filial</h2>
        <p className={styles.hint}>A filial com exceção usa só o que está nela, no lugar do combinado da rede.</p>
        {finance.exceptions.length === 0 && !picked && <p>Nenhuma: todas as lojas seguem o combinado da rede.</p>}
        {finance.exceptions.map((item) => (
          <Exception key={item.branch_id} supplierId={supplierId} item={item} />
        ))}
        {finance.can_manage && finance.branches.length > 0 && (
          <div className={styles.inline}>
            <label>
              Criar exceção para a filial
              <select value={picked ? branch : ""} onChange={(event) => setBranch(event.target.value)}>
                <option value="">Escolha a filial</option>
                {finance.branches.map((item) => (
                  <option key={item.id} value={item.id}>
                    {item.name}
                  </option>
                ))}
              </select>
            </label>
          </div>
        )}
        {picked && (
          <div className={styles.device}>
            <strong>{picked.name}</strong>
            <TermsForm key={picked.id} supplierId={supplierId} branchId={picked.id} terms={network} onDone={() => setBranch("")} onCancel={() => setBranch("")} />
          </div>
        )}
      </section>
      <section className={styles.card}>
        <h2>Histórico</h2>
        {finance.history.length === 0 ? (
          <p className={styles.hint}>Nenhuma mudança ainda.</p>
        ) : (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Quando</th>
                  <th>Quem</th>
                  <th>Vale para</th>
                  <th>Formas de pagamento</th>
                  <th>Taxa de boleto</th>
                </tr>
              </thead>
              <tbody>
                {finance.history.map((item) => (
                  <tr key={`${item.id}${item.removed ? "-tirada" : ""}`}>
                    <td>{momentText(item.at)}</td>
                    <td>{item.user_name}</td>
                    <td>{item.branch_name ?? "Rede"}</td>
                    <td>{item.removed ? "Exceção tirada" : <TermsText terms={item} />}</td>
                    <td>{item.removed ? "—" : feeText(item.bank_fee)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
    </>
  );
}
