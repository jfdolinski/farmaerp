"use client";

import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../../../error-notice";
import { lockProductStockLevel } from "./actions";
import { parseLock, REASON_LABELS, savedText } from "./minmax-logic";
import base from "../../../terminais/page.module.css";

export interface StockLevelRow {
  branch_id: string;
  branch_name: string;
  minimum: number | null;
  maximum: number | null;
  locked: boolean;
  calculated_minimum: number | null;
  calculated_maximum: number | null;
  average: string | null;
  curve: string | null;
  min_days: number | null;
  max_days: number | null;
  calculated_at: string | null;
  stock: string;
  can_manage: boolean;
  history: { fromMinimum: number | null; fromMaximum: number | null; toMinimum: number | null; toMaximum: number | null; reason: string; occurredAt: string }[];
}

const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const quantity = (value: string) => Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 3 });

/** Mínimo e máximo do produto numa filial, com a trava manual. */
export function StockLevel({ productId, row }: { productId: string; row: StockLevelRow }) {
  const [minimum, setMinimum] = useState(row.minimum === null ? "" : String(row.minimum));
  const [maximum, setMaximum] = useState(row.maximum === null ? "" : String(row.maximum));
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();

  const send = (lock: { minimum: number; maximum: number } | null) => {
    setProblem(null);
    startTransition(async () => {
      const response = await lockProductStockLevel(row.branch_id, productId, lock);
      setError(response.ok ? undefined : response.error);
    });
  };
  const lock = () => {
    const parsed = parseLock(minimum, maximum);
    if ("problem" in parsed) setProblem(parsed.problem);
    else send(parsed);
  };
  const stock = Number(row.stock);
  const situation =
    row.minimum === null || row.maximum === null ? "" : stock < row.minimum ? ", abaixo do mínimo" : stock > row.maximum ? ", acima do máximo" : ", dentro";

  return (
    <li>
      {row.branch_name}: <strong>{row.minimum === null ? "sem mínimo e máximo" : savedText(row.minimum, row.maximum, row.locked)}</strong> · estoque de{" "}
      {quantity(row.stock)}
      {situation}
      {row.calculated_at && (
        <small>
          {" "}
          · conta de {day(row.calculated_at)}:{" "}
          {row.calculated_minimum === null
            ? "sem mínimo e máximo (sem venda no período, sem curva ou sem dias na subcategoria)"
            : `${savedText(row.calculated_minimum, row.calculated_maximum, false)} (curva ${row.curve ?? "—"}, ${row.min_days} a ${row.max_days} dias, média limpa de ${quantity(row.average ?? "0")} por mês)`}
        </small>
      )}
      {row.history.length > 0 && (
        <small>
          {" "}
          · mudanças:{" "}
          {row.history
            .map((entry) => `${day(entry.occurredAt)} ${savedText(entry.fromMinimum, entry.fromMaximum, false)} → ${savedText(entry.toMinimum, entry.toMaximum, false)} (${REASON_LABELS[entry.reason] ?? entry.reason})`)
            .join("; ")}
        </small>
      )}
      {row.can_manage && (
        <div className={base.inline}>
          <label>
            Mínimo
            <input aria-label={`Mínimo em ${row.branch_name}`} inputMode="numeric" maxLength={7} size={7} value={minimum} onChange={(event) => setMinimum(event.target.value)} />
          </label>
          <label>
            Máximo
            <input aria-label={`Máximo em ${row.branch_name}`} inputMode="numeric" maxLength={7} size={7} value={maximum} onChange={(event) => setMaximum(event.target.value)} />
          </label>
          <button type="button" disabled={pending} onClick={lock}>
            {row.locked ? "Trocar os valores travados" : "Travar com estes valores"}
          </button>
          {row.locked && (
            <button type="button" disabled={pending} onClick={() => send(null)}>
              Destravar (voltar à conta)
            </button>
          )}
        </div>
      )}
      {problem && (
        <p className={base.error} role="alert">
          {problem}
        </p>
      )}
      <ErrorNotice error={error} />
    </li>
  );
}
