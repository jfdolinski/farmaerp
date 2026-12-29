"use client";

import { useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { levelLabel } from "../regras/format";
import type { NamedOption } from "../regras/ui";
import {
  createDiscounts,
  findDiscountProduct,
} from "./actions";
import {
  DISCOUNT_KINDS,
  type DiscountDraft,
  draftFields,
  draftFinalText,
  draftProblem,
  EMPTY_DRAFT,
  kindLabel,
  PAYMENT_METHODS,
  promotionDefaults,
  promotionFinalPrice,
  readDecimal,
} from "./format";
import styles from "../terminais/page.module.css";
import { formatDecimalText, MONEY, PERCENT_4 } from "../shell/decimal-field";
import { ReasonInput } from "../shell/reason-input";

/** Campos pré-preenchidos de cada linha: ao mudar um, a tela pergunta se muda em todas. */
type Shared = {
  kind: string;
  stacking: string;
  branchId: string;
  start: string;
  end: string;
  reason: string;
};
type SharedField = keyof Shared;

interface Row extends DiscountDraft, Shared {
  key: number;
  /** Produto, fabricante, categoria ou grupo; vazio em "Todos os produtos". */
  targetId: string | null;
  title: string;
  detail: string;
  /** Preço da rede, só do produto (vazio: sem preço cadastrado). */
  price: number | null;
}

const FIELD_LABELS: Record<SharedField, string> = {
  kind: "Tipo",
  stacking: "Combina",
  branchId: "Onde",
  start: "Início",
  end: "Fim",
  reason: "Motivo",
};

/** Nome do "Vale para" nos descontos. */
export const discountLevelLabel = (code: string) =>
  code === "store_default" ? "Todos os produtos" : levelLabel(code);

const STACKING: Record<string, string> = {
  exclusive: "Exclusiva",
  cumulative: "Acumulável",
};

const brl = (value: number) =>
  value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const day = (iso: string) => (iso ? iso.split("-").reverse().join("/") : "");

/**
 * Novo desconto em tabela, igual para todos os "Vale para": o produto entra pelo código de barras e os
 * outros alvos pela lista; cada linha é um desconto, com o tipo e os campos dele. Trocar o "Vale para"
 * não tira o que já está na tabela.
 */
export function DiscountTable({
  name,
  level,
  targets,
  branches,
  customerGroups,
  agreements,
  onCreated,
}: {
  name: string;
  level: string;
  targets: NamedOption[];
  branches: NamedOption[];
  customerGroups: NamedOption[];
  agreements: NamedOption[];
  onCreated: () => void;
}) {
  const [rows, setRows] = useState<Row[]>([]);
  const [defaults, setDefaults] = useState<Shared>(() => ({
    kind: EMPTY_DRAFT.kind,
    ...promotionDefaults(new Date()),
  }));
  const [target, setTarget] = useState({ level, id: "" });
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
    field === "kind"
      ? kindLabel(value)
      : field === "stacking"
      ? STACKING[value]
      : field === "branchId"
        ? branchName(value)
        : field === "reason"
          ? value || "vazio"
          : day(value) || "vazio";

  function include(item: Pick<Row, "level" | "targetId" | "title" | "detail" | "price">): boolean {
    setDone("");
    if (rows.some((row) => row.level === item.level && row.targetId === item.targetId)) {
      setLookupMessage(`${item.title} já está na lista.`);
      return false;
    }
    setLookupMessage("");
    setRows((current) => [...current, { ...EMPTY_DRAFT, ...defaults, ...item, key: nextKey.current++ }]);
    return true;
  }

  const levelName = discountLevelLabel(level);
  const targetId = target.level === level ? target.id : "";
  function includeTarget() {
    if (level === "store_default") {
      include({ level, targetId: null, title: levelName, detail: "Loja inteira", price: null });
      return;
    }
    const found = targets.find((item) => item.id === targetId);
    if (!found) return setLookupMessage("Escolha na lista o que vai entrar.");
    if (include({ level, targetId: found.id, title: found.name, detail: levelName, price: null }))
      setTarget({ level, id: "" });
  }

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
      const added = include({
        level: "product",
        targetId: product.id,
        title: product.name,
        detail: `Código ${product.code}${product.barcode ? ` · ${product.barcode}` : ""}`,
        price: product.price,
      });
      if (!added) return;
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
    // Preço promocional só existe na promoção: em outro tipo, o valor digitado não serve.
    const row = rows.find((item) => item.key === key);
    update(key, {
      [field]: value,
      ...(field === "kind" && row?.mode === "price" ? { mode: "percent", value: "" } : {}),
    });
    if (
      rows.length > 1 &&
      rows.some((row) => row.key !== key && row[field] !== value)
    )
      setAsk({ field, value });
  }

  function applyToAll() {
    if (!ask) return;
    setRows((current) =>
      current.map((row) => ({
        ...row,
        [ask.field]: ask.value,
        ...(ask.field === "kind" && ask.value !== row.kind && row.mode === "price"
          ? { mode: "percent" as const, value: "" }
          : {}),
      })),
    );
    setLineErrors({});
    setDefaults((current) => ({ ...current, [ask.field]: ask.value }));
    setAsk(null);
  }

  function save() {
    setMessage("");
    setDone("");
    setError(undefined);
    if (!name.trim()) return setMessage("Digite o nome do desconto.");
    if (rows.length === 0)
      return setMessage(
        level === "product"
          ? "Leia o código de barras de ao menos um produto."
          : "Inclua ao menos uma linha na tabela.",
      );
    const missing: Record<number, string> = {};
    for (const row of rows) {
      const problem = draftProblem(row);
      if (problem) missing[row.key] = problem;
    }
    setLineErrors(missing);
    if (Object.keys(missing).length > 0)
      return setMessage("Confira as linhas marcadas.");
    startSave(async () => {
      const result = await createDiscounts(
        name.trim(),
        rows.map((row) => ({
          level: row.level,
          targetId: row.targetId,
          kind: row.kind,
          ...draftFields(row),
          stacking: row.stacking,
          branchId: row.branchId || null,
          start: row.start,
          end: row.end || null,
          reason: row.reason.trim() || null,
        })),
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
        `${result.created} ${result.created === 1 ? "desconto criado. Chega" : "descontos criados. Chegam"} aos PDVs na próxima sincronização.`,
      );
      onCreated();
    });
  }

  // As colunas de preço só fazem sentido para produto.
  const hasProduct = rows.some((row) => row.level === "product");
  const onlyProducts = rows.every((row) => row.level === "product");
  const hints = DISCOUNT_KINDS.filter((kind) => rows.some((row) => row.kind === kind.code));

  return (
    <div className={styles.stack}>
      {level === "product" ? (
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
      ) : (
        <div className={styles.inline}>
          {level !== "store_default" && (
            <label>
              {levelName}
              <select
                value={targetId}
                onChange={(event) => {
                  setTarget({ level, id: event.target.value });
                  setLookupMessage("");
                }}
              >
                <option value="">{targets.length === 0 ? "Nenhum cadastrado" : "Selecione"}</option>
                {targets.map((item) => (
                  <option key={item.id} value={item.id}>
                    {item.name}
                  </option>
                ))}
              </select>
            </label>
          )}
          <button type="button" onClick={includeTarget}>
            {level === "store_default" ? "Incluir todos os produtos" : "Incluir"}
          </button>
          {lookupMessage && (
            <span className={styles.warning} role="status">
              {lookupMessage}
            </span>
          )}
        </div>
      )}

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
                <th>{onlyProducts ? "Produto" : "Vale para"}</th>
                {hasProduct && <th>Preço atual</th>}
                <th>Tipo</th>
                <th>Desconto</th>
                <th>Valor</th>
                {hasProduct && <th>Preço final</th>}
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
                const final = draftFinalText(row, row.price);
                const promotional =
                  row.kind === "promotion" && row.mode === "price"
                    ? promotionFinalPrice(row.price, "price", readDecimal(row.value))
                    : null;
                const noDiscount =
                  promotional !== null &&
                  row.price !== null &&
                  promotional >= row.price;
                return (
                  <tr key={row.key}>
                    <td>
                      <strong>{row.title}</strong>
                      <small>{row.detail}</small>
                      {lineErrors[row.key] && (
                        <small className={styles.warning} role="alert">
                          {lineErrors[row.key]}
                        </small>
                      )}
                    </td>
                    {hasProduct && (
                      <td>
                        {row.level !== "product"
                          ? "—"
                          : row.price === null
                            ? "Sem preço"
                            : brl(row.price)}
                      </td>
                    )}
                    <td>
                      <select
                        value={row.kind}
                        aria-label="Tipo"
                        onChange={(event) =>
                          changeShared(row.key, "kind", event.target.value)
                        }
                      >
                        {/* Cupom novo se cadastra na aba Cupons. */}
                        {DISCOUNT_KINDS.filter((kind) => kind.code !== "coupon").map((kind) => (
                          <option key={kind.code} value={kind.code}>
                            {kind.label}
                          </option>
                        ))}
                      </select>
                    </td>
                    <td>
                      {row.kind === "promotion" && row.level === "product" ? (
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
                      ) : row.kind === "buy_x_pay_y" ? (
                        "Unidades"
                      ) : (
                        "Percentual (%)"
                      )}
                    </td>
                    <td>
                      <ValueFields
                        row={row}
                        customerGroups={customerGroups}
                        agreements={agreements}
                        onChange={(change) => update(row.key, change)}
                      />
                    </td>
                    {hasProduct && (
                      <td>
                        {(row.level === "product" && final) || "—"}
                        {noDiscount && (
                          <small className={styles.warning}>
                            Sem desconto pelo preço atual
                          </small>
                        )}
                      </td>
                    )}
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
                      <ReasonInput
                        place={row.level === "product" ? "discount.promotions" : "discount.create"}
                        value={row.reason}
                        size={Math.max(24, row.reason.length + 2)}
                        ariaLabel="Motivo"
                        onValue={(reason) => update(row.key, { reason })}
                        onCommit={(value) => {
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
                        aria-label={`Tirar ${row.title} da lista`}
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

      {hints.map((kind) => (
        <p key={kind.code} className={styles.hint}>
          <strong>{kind.label}:</strong> {kind.hint}
        </p>
      ))}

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

/** Campos do valor, conforme o tipo do desconto da linha. */
function ValueFields({
  row,
  customerGroups,
  agreements,
  onChange,
}: {
  row: Row;
  customerGroups: NamedOption[];
  agreements: NamedOption[];
  onChange: (change: Partial<Row>) => void;
}) {
  const price = row.kind === "promotion" && row.mode === "price";
  const units = (field: "buy" | "pay" | "from", label: string) => (
    <input
      value={row[field]}
      inputMode="numeric"
      maxLength={2}
      size={3}
      aria-label={label}
      onChange={(event) => onChange({ [field]: event.target.value })}
    />
  );
  const choose = (
    field: "method" | "customerGroupId" | "agreementId",
    label: string,
    options: NamedOption[],
  ) => (
    <select
      value={row[field]}
      aria-label={label}
      onChange={(event) => onChange({ [field]: event.target.value })}
    >
      <option value="">{options.length === 0 ? `${label}: nenhum cadastrado` : label}</option>
      {options.map((item) => (
        <option key={item.id} value={item.id}>
          {item.name}
        </option>
      ))}
    </select>
  );
  const line = {
    display: "inline-flex",
    alignItems: "center",
    gap: 6,
    whiteSpace: "nowrap",
  } as const;

  if (row.kind === "buy_x_pay_y")
    return (
      <span style={line}>
        Leve {units("buy", "Leve")} pague {units("pay", "Pague")}
      </span>
    );
  return (
    <span style={line}>
      <input
        value={row.value}
        inputMode="decimal"
        size={9}
        aria-label={price ? "Preço promocional" : "Percentual"}
        placeholder={price ? "R$" : "%"}
        onChange={(event) => onChange({ value: event.target.value })}
        onBlur={() => {
          const next = formatDecimalText(row.value, price ? MONEY : PERCENT_4);
          if (next !== row.value) onChange({ value: next });
        }}
      />
      {row.kind === "quantity" && (
        <>
          a partir da {units("from", "A partir da unidade")} ª unidade
        </>
      )}
      {row.kind === "payment_method" &&
        choose(
          "method",
          "Forma de pagamento",
          Object.entries(PAYMENT_METHODS).map(([id, label]) => ({ id, name: label })),
        )}
      {row.kind === "customer_group" &&
        choose("customerGroupId", "Grupo de clientes", customerGroups)}
      {row.kind === "agreement" &&
        choose("agreementId", "Convênio", agreements)}
      {row.kind === "cart_total" && (
        <>
          em compras a partir de
          <input
            value={row.minTotal}
            inputMode="decimal"
            size={9}
            placeholder="R$"
            aria-label="Compra a partir de"
            onChange={(event) => onChange({ minTotal: event.target.value })}
            onBlur={() => {
              const next = formatDecimalText(row.minTotal, MONEY);
              if (next !== row.minTotal) onChange({ minTotal: next });
            }}
          />
        </>
      )}
      {row.kind === "coupon" && (
        <input
          value={row.coupon}
          maxLength={20}
          size={14}
          placeholder="Código do cupom"
          aria-label="Código do cupom"
          onChange={(event) => onChange({ coupon: event.target.value })}
        />
      )}
    </span>
  );
}
