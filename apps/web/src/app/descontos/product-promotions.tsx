"use client";

import { useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import type { NamedOption } from "../regras/ui";
import {
  createProductPromotions,
  type DiscountProduct,
  findDiscountProduct,
} from "./actions";
import { promotionDefaults, promotionFinalPrice, readDecimal } from "./format";
import styles from "../terminais/page.module.css";
import { formatDecimalText, MONEY, PERCENT_4 } from "../shell/decimal-field";

/** Campos pré-preenchidos de cada linha: ao mudar um, a tela pergunta se muda em todas. */
type Shared = {
  stacking: string;
  branchId: string;
  start: string;
  end: string;
  reason: string;
};
type SharedField = keyof Shared;

interface Row extends Shared {
  key: number;
  product: DiscountProduct;
  mode: "percent" | "price";
  value: string;
}

const FIELD_LABELS: Record<SharedField, string> = {
  stacking: "Combina",
  branchId: "Onde",
  start: "Início",
  end: "Fim",
  reason: "Motivo",
};

const STACKING: Record<string, string> = {
  exclusive: "Exclusiva",
  cumulative: "Acumulável",
};

const brl = (value: number) =>
  value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const day = (iso: string) => (iso ? iso.split("-").reverse().join("/") : "");

/**
 * Novo desconto com "Vale para: Produto": lê os códigos de barras e monta a tabela, uma promoção por
 * produto, com os campos já preenchidos (Exclusiva, rede inteira, de hoje até o fim do mês).
 */
export function ProductPromotions({
  name,
  branches,
}: {
  name: string;
  branches: NamedOption[];
}) {
  const [rows, setRows] = useState<Row[]>([]);
  const [defaults, setDefaults] = useState<Shared>(() =>
    promotionDefaults(new Date()),
  );
  const [code, setCode] = useState("");
  const [lookupMessage, setLookupMessage] = useState("");
  const [ask, setAsk] = useState<{ field: SharedField; value: string } | null>(
    null,
  );
  const [error, setError] = useState<ApiError>();
  const [message, setMessage] = useState("");
  const [lineErrors, setLineErrors] = useState<Record<number, string>>({});
  const [done, setDone] = useState("");
  const [searching, startSearch] = useTransition();
  const [saving, startSave] = useTransition();
  const nextKey = useRef(1);
  const codeInput = useRef<HTMLInputElement>(null);

  const branchName = (id: string) =>
    id
      ? (branches.find((branch) => branch.id === id)?.name ?? "")
      : "Rede inteira";
  const shownValue = (field: SharedField, value: string) =>
    field === "stacking"
      ? STACKING[value]
      : field === "branchId"
        ? branchName(value)
        : field === "reason"
          ? value || "vazio"
          : day(value);

  function lookup() {
    const typed = code.trim();
    if (!typed) return;
    setLookupMessage("");
    setDone("");
    startSearch(async () => {
      const result = await findDiscountProduct(typed);
      if (result.error) return setError(result.error);
      setError(undefined);
      const product = result.product;
      if (!product)
        return setLookupMessage("Produto não encontrado. Confira o código.");
      if (rows.some((row) => row.product.id === product.id))
        return setLookupMessage(`${product.name} já está na lista.`);
      setRows((current) => [
        ...current,
        {
          key: nextKey.current++,
          product,
          mode: "percent",
          value: "",
          ...defaults,
        },
      ]);
      setCode("");
      codeInput.current?.focus();
    });
  }

  function update(key: number, change: Partial<Row>) {
    setRows((current) =>
      current.map((row) => (row.key === key ? { ...row, ...change } : row)),
    );
    setLineErrors((current) => {
      const next = { ...current };
      delete next[key];
      return next;
    });
  }

  /** Mudou um campo pré-preenchido: muda na linha e, com mais de uma linha, pergunta das outras. */
  function changeShared(key: number, field: SharedField, value: string) {
    update(key, { [field]: value });
    if (
      rows.length > 1 &&
      rows.some((row) => row.key !== key && row[field] !== value)
    )
      setAsk({ field, value });
  }

  function applyToAll() {
    if (!ask) return;
    setRows((current) =>
      current.map((row) => ({ ...row, [ask.field]: ask.value })),
    );
    setDefaults((current) => ({ ...current, [ask.field]: ask.value }));
    setAsk(null);
  }

  function save() {
    setMessage("");
    setDone("");
    setError(undefined);
    if (!name.trim()) return setMessage("Digite o nome do desconto.");
    if (rows.length === 0)
      return setMessage("Leia o código de barras de ao menos um produto.");
    const missing: Record<number, string> = {};
    for (const row of rows) {
      const value = readDecimal(row.value);
      if (value === null || value <= 0)
        missing[row.key] =
          row.mode === "percent"
            ? "Digite o percentual."
            : "Digite o preço promocional.";
      else if (row.mode === "percent" && value > 100)
        missing[row.key] = "O percentual vai até 100.";
      else if (!row.start || !row.end)
        missing[row.key] = "Preencha o início e o fim.";
      else if (row.end < row.start)
        missing[row.key] = "O fim é antes do início.";
    }
    setLineErrors(missing);
    if (Object.keys(missing).length > 0)
      return setMessage("Confira as linhas marcadas.");
    startSave(async () => {
      const result = await createProductPromotions(
        name.trim(),
        rows.map((row) => {
          const value = readDecimal(row.value);
          return {
            productId: row.product.id,
            percent: row.mode === "percent" ? value : null,
            promoPrice: row.mode === "price" ? value : null,
            stacking: row.stacking,
            branchId: row.branchId || null,
            start: row.start,
            end: row.end,
            reason: row.reason.trim() || null,
          };
        }),
      );
      if (result.error) return setError(result.error);
      if (result.errors && result.errors.length > 0) {
        const byKey: Record<number, string> = {};
        for (const item of result.errors) {
          const row = rows[item.line - 1];
          if (row) byKey[row.key] = item.message;
        }
        setLineErrors(byKey);
        return setMessage("Nada foi gravado. Confira as linhas marcadas.");
      }
      setRows([]);
      setAsk(null);
      setDone(
        `${result.created} ${result.created === 1 ? "promoção criada" : "promoções criadas"}. Chegam aos PDVs na próxima sincronização.`,
      );
    });
  }

  return (
    <div className={styles.stack}>
      <div className={styles.inline}>
        <label>
          Código de barras
          <input
            ref={codeInput}
            value={code}
            maxLength={30}
            size={22}
            placeholder="Leia ou digite e tecle Enter"
            onChange={(event) => {
              setCode(event.target.value);
              setLookupMessage("");
            }}
            onKeyDown={(event) => {
              if (event.key === "Enter") {
                event.preventDefault();
                lookup();
              }
            }}
          />
        </label>
        <button type="button" onClick={lookup} disabled={searching}>
          Incluir
        </button>
        {lookupMessage && (
          <span className={styles.warning} role="status">
            {lookupMessage}
          </span>
        )}
      </div>

      {ask && (
        <div className={styles.inline} role="status">
          <span>
            Mudar {FIELD_LABELS[ask.field]} para{" "}
            <strong>{shownValue(ask.field, ask.value)}</strong> em todas as
            linhas?
          </span>
          <button type="button" onClick={applyToAll}>
            Mudar em todas
          </button>
          <button type="button" onClick={() => setAsk(null)}>
            Só nesta
          </button>
        </div>
      )}

      {rows.length > 0 && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Produto</th>
                <th>Preço atual</th>
                <th>Desconto</th>
                <th>Valor</th>
                <th>Preço final</th>
                <th>Tipo</th>
                <th>Combina</th>
                <th>Onde</th>
                <th>Início</th>
                <th>Fim</th>
                <th>Motivo (opcional)</th>
                <th aria-label="Tirar da lista" />
              </tr>
            </thead>
            <tbody>
              {rows.map((row) => {
                const final = promotionFinalPrice(
                  row.product.price,
                  row.mode,
                  readDecimal(row.value),
                );
                const noDiscount =
                  final !== null &&
                  row.product.price !== null &&
                  final >= row.product.price;
                return (
                  <tr key={row.key}>
                    <td>
                      <strong>{row.product.name}</strong>
                      <br />
                      <small>
                        Código {row.product.code}
                        {row.product.barcode ? ` · ${row.product.barcode}` : ""}
                      </small>
                      {lineErrors[row.key] && (
                        <>
                          <br />
                          <small className={styles.warning} role="alert">
                            {lineErrors[row.key]}
                          </small>
                        </>
                      )}
                    </td>
                    <td>
                      {row.product.price === null
                        ? "Sem preço"
                        : brl(row.product.price)}
                    </td>
                    <td>
                      <select
                        value={row.mode}
                        aria-label="Desconto em percentual ou preço promocional"
                        onChange={(event) =>
                          update(row.key, {
                            mode: event.target.value as Row["mode"],
                          })
                        }
                      >
                        <option value="percent">Percentual (%)</option>
                        <option value="price">Preço promocional (R$)</option>
                      </select>
                    </td>
                    <td>
                      <input
                        value={row.value}
                        inputMode="decimal"
                        size={9}
                        aria-label={
                          row.mode === "percent"
                            ? "Percentual"
                            : "Preço promocional"
                        }
                        placeholder={row.mode === "percent" ? "%" : "R$"}
                        onChange={(event) =>
                          update(row.key, { value: event.target.value })
                        }
                        onBlur={() => {
                          const next = formatDecimalText(row.value, row.mode === "percent" ? PERCENT_4 : MONEY);
                          if (next !== row.value) update(row.key, { value: next });
                        }}
                      />
                    </td>
                    <td>
                      {final === null ? "—" : brl(final)}
                      {noDiscount && (
                        <>
                          <br />
                          <small className={styles.warning}>
                            Sem desconto pelo preço atual
                          </small>
                        </>
                      )}
                    </td>
                    <td>Promoção</td>
                    <td>
                      <select
                        value={row.stacking}
                        aria-label="Combina"
                        onChange={(event) =>
                          changeShared(row.key, "stacking", event.target.value)
                        }
                      >
                        <option value="exclusive">
                          Exclusiva (vale sozinha, se der mais)
                        </option>
                        <option value="cumulative">
                          Acumulável (soma com os outros)
                        </option>
                      </select>
                    </td>
                    <td>
                      <select
                        value={row.branchId}
                        aria-label="Onde"
                        onChange={(event) =>
                          changeShared(row.key, "branchId", event.target.value)
                        }
                      >
                        <option value="">Rede inteira</option>
                        {branches.map((branch) => (
                          <option key={branch.id} value={branch.id}>
                            {branch.name}
                          </option>
                        ))}
                      </select>
                    </td>
                    <td>
                      <input
                        type="date"
                        value={row.start}
                        aria-label="Início"
                        onChange={(event) =>
                          changeShared(row.key, "start", event.target.value)
                        }
                      />
                    </td>
                    <td>
                      <input
                        type="date"
                        value={row.end}
                        aria-label="Fim"
                        onChange={(event) =>
                          changeShared(row.key, "end", event.target.value)
                        }
                      />
                    </td>
                    <td>
                      <input
                        value={row.reason}
                        maxLength={500}
                        size={Math.max(24, row.reason.length + 2)}
                        aria-label="Motivo"
                        onChange={(event) =>
                          update(row.key, { reason: event.target.value })
                        }
                        onBlur={(event) => {
                          const value = event.target.value;
                          if (
                            rows.length > 1 &&
                            rows.some(
                              (other) =>
                                other.key !== row.key && other.reason !== value,
                            )
                          ) {
                            setAsk({ field: "reason", value });
                          }
                        }}
                      />
                    </td>
                    <td>
                      <button
                        type="button"
                        aria-label={`Tirar ${row.product.name} da lista`}
                        onClick={() =>
                          setRows((current) =>
                            current.filter((item) => item.key !== row.key),
                          )
                        }
                      >
                        Tirar
                      </button>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}

      <div className={styles.inline}>
        <button type="button" onClick={save} disabled={saving}>
          {rows.length > 1
            ? `Criar ${rows.length} descontos`
            : "Criar desconto"}
        </button>
        {message && (
          <span className={styles.warning} role="alert">
            {message}
          </span>
        )}
      </div>
      <ErrorNotice error={error} />
      {done && (
        <p className={styles.success} role="status">
          {done}
        </p>
      )}
    </div>
  );
}
