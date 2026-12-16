"use client";

import { useMemo, useState } from "react";
import styles from "../terminais/page.module.css";

/** Uma mudança: o que mudou, onde, o valor de antes e o de depois, a origem ou o motivo e quem fez. */
export interface PriceHistoryRow {
  occurred_at: string;
  kind: PriceHistoryKind;
  place: string;
  before_value: string | null;
  after_value: string | null;
  origin: string | null;
  author: string | null;
}

export type PriceHistoryKind =
  | "price"
  | "margin"
  | "reference_cost"
  | "pmc"
  | "purchase_cost"
  | "average_cost";

export const PRICE_HISTORY_KINDS: Record<PriceHistoryKind, string> = {
  price: "Preço de venda",
  margin: "Margem",
  reference_cost: "Custo de referência",
  pmc: "PMC",
  purchase_cost: "Custo da compra",
  average_cost: "Custo médio",
};

const whenText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", {
    dateStyle: "short",
    timeStyle: "short",
    timeZone: "America/Sao_Paulo",
  });

/** Valor de cada tipo: margem em %, custos com até 4 casas, preço e PMC com 2. */
export function priceHistoryValue(
  kind: PriceHistoryKind,
  value: string | null,
): string {
  if (value === null) return "—";
  const number = Number(value);
  if (kind === "margin")
    return `${number.toLocaleString("pt-BR", { maximumFractionDigits: 2 })}%`;
  const cost =
    kind === "reference_cost" ||
    kind === "purchase_cost" ||
    kind === "average_cost";
  return number.toLocaleString("pt-BR", {
    style: "currency",
    currency: "BRL",
    minimumFractionDigits: 2,
    maximumFractionDigits: cost ? 4 : 2,
  });
}

/**
 * Histórico de preços do produto numa tabela só, uma linha por mudança, com filtro por tipo e por
 * lugar (rede, filial ou estado do PMC). Vem tudo, até as 500 mudanças mais recentes.
 */
export function PriceHistory({ rows }: { rows: PriceHistoryRow[] }) {
  const [kind, setKind] = useState<PriceHistoryKind | "">("");
  const [place, setPlace] = useState("");
  const places = useMemo(
    () =>
      [...new Set(rows.map((row) => row.place))].sort((a, b) =>
        a.localeCompare(b, "pt-BR"),
      ),
    [rows],
  );
  const kinds = useMemo(() => new Set(rows.map((row) => row.kind)), [rows]);
  const shown = rows.filter(
    (row) => (!kind || row.kind === kind) && (!place || row.place === place),
  );

  return (
    <details className={styles.reason} open>
      <summary>Histórico de preços</summary>
      <div className={styles.inline}>
        <label>
          O que
          <select
            value={kind}
            onChange={(event) =>
              setKind(event.target.value as PriceHistoryKind | "")
            }
            aria-label="Filtrar por tipo"
          >
            <option value="">Tudo</option>
            {(Object.keys(PRICE_HISTORY_KINDS) as PriceHistoryKind[])
              .filter((item) => kinds.has(item))
              .map((item) => (
                <option key={item} value={item}>
                  {PRICE_HISTORY_KINDS[item]}
                </option>
              ))}
          </select>
        </label>
        <label>
          Onde
          <select
            value={place}
            onChange={(event) => setPlace(event.target.value)}
            aria-label="Filtrar por lugar"
          >
            <option value="">Todos</option>
            {places.map((item) => (
              <option key={item} value={item}>
                {item}
              </option>
            ))}
          </select>
        </label>
      </div>
      {shown.length === 0 ? (
        <p className={styles.hint}>
          {rows.length === 0
            ? "Nenhuma mudança de preço ainda."
            : "Nenhuma mudança com esses filtros."}
        </p>
      ) : (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Quando</th>
                <th>Onde</th>
                <th>O que</th>
                <th>Antes</th>
                <th>Depois</th>
                <th>Origem ou motivo</th>
                <th>Quem</th>
              </tr>
            </thead>
            <tbody>
              {shown.map((row, index) => (
                <tr key={index}>
                  <td>{whenText(row.occurred_at)}</td>
                  <td>{row.place}</td>
                  <td>{PRICE_HISTORY_KINDS[row.kind]}</td>
                  <td>{priceHistoryValue(row.kind, row.before_value)}</td>
                  <td>
                    {row.kind === "price" && row.after_value === null
                      ? "Segue a rede"
                      : priceHistoryValue(row.kind, row.after_value)}
                  </td>
                  <td>{row.origin ?? ""}</td>
                  <td>{row.author ?? ""}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {rows.length >= 500 && (
        <p className={styles.hint}>Mostrando as 500 mudanças mais recentes.</p>
      )}
    </details>
  );
}
