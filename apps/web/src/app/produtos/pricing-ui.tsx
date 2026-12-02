"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { ProductFormState, setPricing } from "./actions";
import { keepValues } from "../shell/keep-values";

export interface Pricing {
  can_edit: boolean;
  network: { margin_percent: number | null; reference_cost: number | null } | null;
  branches: { branch_id: string; branch_name: string; margin_percent: number | null; reference_cost: number | null; own: boolean; can_edit: boolean }[];
  history: { created_at: string; branch_name: string | null; margin_percent: number | null; reference_cost: number | null; reason: string | null; user_name: string | null }[];
}

const percentText = (value: number | null) => (value === null ? "—" : `${value.toLocaleString("pt-BR", { maximumFractionDigits: 2 })}%`);
const costText = (value: number | null) =>
  value === null ? "—" : value.toLocaleString("pt-BR", { style: "currency", currency: "BRL", maximumFractionDigits: 4 });
const whenText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

/** Margem e custo de referência do produto: usados na sugestão de preço da entrada de mercadoria. */
export function PricingSection({ productId, pricing }: { productId: string; pricing: Pricing }) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(setPricing, {});
  return (
    <div className={styles.stack}>
      <p className={styles.hint}>
        A margem é sobre o preço (preço = custo ÷ (1 − margem)). A entrada de mercadoria usa a margem para sugerir o preço novo e, ao
        finalizar a atualização de preços, grava o custo e a margem da filial.
      </p>
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Onde</th>
              <th>Margem</th>
              <th>Custo de referência</th>
              <th />
            </tr>
          </thead>
          <tbody>
            <tr>
              <td>Rede</td>
              <td>{percentText(pricing.network?.margin_percent ?? null)}</td>
              <td>{costText(pricing.network?.reference_cost ?? null)}</td>
              <td />
            </tr>
            {pricing.branches.map((row) => (
              <tr key={row.branch_id}>
                <td>{row.branch_name}</td>
                <td>{percentText(row.margin_percent)}</td>
                <td>{costText(row.reference_cost)}</td>
                <td>{row.own ? "Da filial" : "Segue a rede"}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {pricing.can_edit && (
        <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
          <input type="hidden" name="productId" value={productId} />
          <div className={styles.inline}>
            <label>
              Onde
              <select name="branchId" defaultValue="">
                <option value="">Rede</option>
                {pricing.branches
                  .filter((row) => row.can_edit)
                  .map((row) => (
                    <option key={row.branch_id} value={row.branch_id}>
                      {row.branch_name}
                    </option>
                  ))}
              </select>
            </label>
            <label>
              Margem (%)
              <input name="margin" inputMode="decimal" size={7} placeholder="35,00" />
            </label>
            <label>
              Custo de referência
              <input name="cost" inputMode="decimal" size={10} placeholder="0,00" />
            </label>
            <label>
              Motivo (opcional)
              <input name="reason" maxLength={200} />
            </label>
            <button type="submit" disabled={pending}>
              {pending ? "Salvando..." : "Salvar margem e custo"}
            </button>
          </div>
          {state.done && !state.error && <p className={styles.success}>Margem e custo salvos.</p>}
          <ErrorNotice error={state.error} />
        </form>
      )}
      {pricing.history.length > 0 && (
        <details className={styles.reason}>
          <summary>Histórico de margem e custo</summary>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Quando</th>
                  <th>Onde</th>
                  <th>Margem</th>
                  <th>Custo</th>
                  <th>Motivo</th>
                  <th>Quem</th>
                </tr>
              </thead>
              <tbody>
                {pricing.history.map((row, index) => (
                  <tr key={index}>
                    <td>{whenText(row.created_at)}</td>
                    <td>{row.branch_name ?? "Rede"}</td>
                    <td>{percentText(row.margin_percent)}</td>
                    <td>{costText(row.reference_cost)}</td>
                    <td>{row.reason ?? ""}</td>
                    <td>{row.user_name ?? ""}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </details>
      )}
    </div>
  );
}
