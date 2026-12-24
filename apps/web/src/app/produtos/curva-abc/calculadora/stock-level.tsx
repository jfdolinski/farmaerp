"use client";

import { type FormEvent, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../../../error-notice";
import { saveStockShelf, unlockProductStockLevel } from "./actions";
import { REASON_LABELS, savedText, shelfChanges, type ShelfFields } from "./minmax-logic";
import table from "./calculator.module.css";
import base from "../../../terminais/page.module.css";

export interface StockLevelRow {
  branch_id: string;
  branch_name: string;
  /** Zero quando a filial não tem cálculo para o produto. */
  minimum: number;
  maximum: number;
  financing: number;
  facing: number;
  /** Último dia em que valem (aaaa-mm-dd); nulo não vence. Vencido conta como zero na compra. */
  financing_until: string | null;
  facing_until: string | null;
  financing_expired: boolean;
  facing_expired: boolean;
  /** Curva ABC de agora; `curve` é a usada na última conta do mínimo e máximo. */
  abc_curve: string | null;
  /** Travado à mão antes de o mínimo e o máximo passarem a ser só calculados. */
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
  history: { fromMinimum: number | null; fromMaximum: number | null; toMinimum: number | null; toMaximum: number | null; reason: string; occurredAt: string;
    fromFinancing: number | null; toFinancing: number | null; fromFacing: number | null; toFacing: number | null;
    fromFinancingUntil?: string | null; toFinancingUntil?: string | null; fromFacingUntil?: string | null; toFacingUntil?: string | null }[];
}

const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const quantity = (value: string) => Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 3 });

const dateText = (value: string | null | undefined) => (value ? value.split("-").reverse().join("/") : "sem prazo");

/** O que mudou, por extenso: o mínimo e o máximo ou, na troca da prateleira, o faceamento e o financiamento. */
function changeText(entry: StockLevelRow["history"][number]): string {
  if (entry.reason !== "shelf") {
    return `${savedText(entry.fromMinimum, entry.fromMaximum, false)} → ${savedText(entry.toMinimum, entry.toMaximum, false)} (${REASON_LABELS[entry.reason] ?? entry.reason})`;
  }
  return [
    entry.fromFacing === entry.toFacing ? null : `faceamento ${entry.fromFacing} → ${entry.toFacing}`,
    entry.fromFinancing === entry.toFinancing ? null : `financiamento ${entry.fromFinancing} → ${entry.toFinancing}`,
    (entry.fromFacingUntil ?? null) === (entry.toFacingUntil ?? null) ? null : `validade do faceamento ${dateText(entry.fromFacingUntil)} → ${dateText(entry.toFacingUntil)}`,
    (entry.fromFinancingUntil ?? null) === (entry.toFinancingUntil ?? null) ? null : `validade do financiamento ${dateText(entry.fromFinancingUntil)} → ${dateText(entry.toFinancingUntil)}`,
  ].filter(Boolean).join(", ");
}

const savedFields = (row: StockLevelRow): ShelfFields => ({
  facing: String(row.facing),
  facingUntil: row.facing_until ?? "",
  financing: String(row.financing),
  financingUntil: row.financing_until ?? "",
});

const SHELF_LABELS = { facing: "Faceamento", financing: "Financiamento" } as const;

/** Tabela do produto por filial: só o faceamento, o financiamento e as validades são editáveis. */
export function StockLevels({ productId, rows }: { productId: string; rows: StockLevelRow[] }) {
  const [drafts, setDrafts] = useState<Record<string, ShelfFields>>({});
  const [problem, setProblem] = useState<string | null>(null);
  const [message, setMessage] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();
  const found = shelfChanges(rows.map((row) => ({ ...row, saved: savedFields(row) })), drafts);
  const dirty = "problem" in found || found.changes.length > 0;

  const begin = () => {
    setProblem(null);
    setMessage(null);
    setError(undefined);
  };
  const save = (event: FormEvent) => {
    event.preventDefault();
    begin();
    if ("problem" in found) return setProblem(found.problem);
    startTransition(async () => {
      // Cada filial grava à parte: a que falhar continua digitada na tela.
      const done: string[] = [];
      for (const change of found.changes) {
        const response = await saveStockShelf(change.branchId, [{ productId, ...change.item }]);
        if (!response.ok) {
          setError(response.error);
          setProblem(`Não gravou em ${change.branchName}.${done.length > 0 ? ` Já gravado em ${done.join(", ")}.` : ""}`);
          return;
        }
        done.push(change.branchName);
        setDrafts((previous) => Object.fromEntries(Object.entries(previous).filter(([id]) => id !== change.branchId)));
      }
      setMessage(`Gravado em ${done.join(", ")}.`);
    });
  };
  const unlock = (branchId: string) => {
    begin();
    startTransition(async () => {
      const response = await unlockProductStockLevel(branchId, productId);
      setError(response.ok ? undefined : response.error);
    });
  };

  const cells = (row: StockLevelRow, field: "facing" | "financing") => {
    const dateField = `${field}Until` as const;
    const saved = savedFields(row);
    const fields = drafts[row.branch_id] ?? saved;
    const change = (name: keyof ShelfFields, value: string) => {
      setMessage(null);
      setDrafts((previous) => ({ ...previous, [row.branch_id]: { ...(previous[row.branch_id] ?? saved), [name]: value } }));
    };
    const expired = row[`${field}_expired`] && fields[dateField] === saved[dateField];
    return (
      <>
        <td>
          {row.can_manage ? (
            <input aria-label={`${SHELF_LABELS[field]} em ${row.branch_name}`} inputMode="numeric" maxLength={7} size={7} value={fields[field]}
              onFocus={(event) => event.currentTarget.select()} onChange={(event) => change(field, event.target.value)} />
          ) : (
            quantity(String(row[field]))
          )}
        </td>
        <td>
          {row.can_manage ? (
            <input aria-label={`Validade do ${SHELF_LABELS[field].toLowerCase()} em ${row.branch_name}`} type="date" min="2000-01-01" max="2099-12-31" value={fields[dateField]}
              onChange={(event) => change(dateField, event.target.value)} />
          ) : (
            dateText(row[`${field}_until`])
          )}
          {expired && <small className={base.warning}>Vencido: conta como zero</small>}
        </td>
      </>
    );
  };

  return (
    <form className={table.levelsForm} onSubmit={save}>
      <div className={`${base.tableWrap} ${table.levels}`}>
        <table>
          <thead>
            <tr>
              <th>Filial</th>
              <th>Estoque</th>
              <th>Curva ABC</th>
              <th>Mínimo</th>
              <th>Máximo</th>
              <th>Faceamento</th>
              <th>Validade do faceamento</th>
              <th>Financiamento</th>
              <th>Validade do financiamento</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((row) => (
              <tr key={row.branch_id}>
                <td>{row.branch_name}</td>
                <td>{quantity(row.stock)}</td>
                <td>{row.abc_curve ?? "Sem curva"}</td>
                <td>
                  {quantity(String(row.minimum))}
                  {row.locked && <small className={base.warning}>Travado à mão</small>}
                  {row.locked && row.can_manage && (
                    <button type="button" disabled={pending} onClick={() => unlock(row.branch_id)}>
                      Voltar ao calculado
                    </button>
                  )}
                </td>
                <td>{quantity(String(row.maximum))}</td>
                {cells(row, "facing")}
                {cells(row, "financing")}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {rows.some((row) => row.can_manage) && (
        <div className={base.inline}>
          <button type="submit" disabled={pending || !dirty}>
            {pending ? "Gravando..." : "Salvar faceamento e financiamento"}
          </button>
          {dirty && (
            <button type="button" disabled={pending} onClick={() => { begin(); setDrafts({}); }}>
              Desfazer
            </button>
          )}
        </div>
      )}
      {problem && (
        <p className={base.error} role="alert">
          {problem}
        </p>
      )}
      {message && (
        <p className={base.success} role="status">
          {message}
        </p>
      )}
      <ErrorNotice error={error} />
      {rows.some((row) => row.calculated_at || row.history.length > 0) && (
        <details>
          <summary>Como foi calculado e últimas mudanças</summary>
          <ul className={base.bullets}>
            {rows.filter((row) => row.calculated_at || row.history.length > 0).map((row) => (
              <li key={row.branch_id}>
                {row.branch_name}
                {row.calculated_at && (
                  <small>
                    {" "}
                    · conta de {day(row.calculated_at)}:{" "}
                    {row.calculated_minimum === null
                      ? "sem mínimo e máximo (sem venda no período, sem curva ou sem dias na subcategoria)"
                      : `${savedText(row.calculated_minimum, row.calculated_maximum, false)} (curva ${row.curve ?? "—"}, ${row.min_days} a ${row.max_days} dias, média limpa de ${quantity(row.average ?? "0")} por mês)`}
                  </small>
                )}
                {row.history.length > 0 && <small> · mudanças: {row.history.map((entry) => `${day(entry.occurredAt)} ${changeText(entry)}`).join("; ")}</small>}
              </li>
            ))}
          </ul>
        </details>
      )}
    </form>
  );
}
