"use client";

import { useActionState, useEffect, useRef } from "react";
import { ErrorNotice } from "../error-notice";
import {
  addPmc,
  ProductFormState,
  reactivateProduct,
} from "./actions";
import { REGION_LABELS, STATUS_LABELS } from "./commercial-format";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import { formatDecimalOnBlur, MONEY } from "../shell/decimal-field";
import { ReasonInput } from "../shell/reason-input";

export interface BranchRow {
  branch_id: string;
  branch_name: string;
  state: string | null;
  pmc_region: string | null;
  status: string;
  exception_price: string | null;
  effective_price: string | null;
  pmc: string | null;
  above_pmc: boolean;
  /** Preço fábrica do Catálogo no estado da filial. */
  factory_price: string | null;
  sellable: boolean | null;
  notice: string | null;
  /** Sem status próprio: a filial segue o status da rede. */
  follows_network: boolean;
}

export interface PmcRow {
  state: string;
  pmc_region: string | null;
  value: string;
  source: string;
  created_at: string;
  author: string | null;
  /** Só no do Catálogo: o valor baixado e o fator que o divide. */
  full_value: string | null;
  factor: string | null;
}

export interface PriceEvent {
  branch_id: string | null;
  branch_name: string | null;
  price: string | null;
  reason: string | null;
  created_at: string;
  author: string | null;
}

export interface StatusEvent {
  branch_name: string | null;
  /** Mudança do status da rede (sem filial). */
  network: boolean;
  /** A filial passou a seguir o status da rede. */
  follows_network: boolean;
  old_status: string;
  new_status: string;
  reason: string;
  created_at: string;
  author: string | null;
}

const STATES = [
  "AC", "AL", "AM", "AP", "BA", "CE", "DF", "ES", "GO", "MA", "MG", "MS", "MT", "PA",
  "PB", "PE", "PI", "PR", "RJ", "RN", "RO", "RR", "RS", "SC", "SE", "SP", "TO",
];

export function RegionSelect({ value, disabled }: { value?: string | null; disabled?: boolean }) {
  return (
    <label>
      Região especial
      <select name="region" defaultValue={value ?? ""} disabled={disabled}>
        <option value="">Nenhuma</option>
        {Object.entries(REGION_LABELS).map(([key, label]) => (
          <option key={key} value={key}>
            {label}
          </option>
        ))}
      </select>
    </label>
  );
}

export function StateSelect({ value, disabled, required }: { value?: string | null; disabled?: boolean; required?: boolean }) {
  return (
    <label>
      Estado
      <select name="state" defaultValue={value ?? ""} disabled={disabled} required={required}>
        <option value="">Selecione</option>
        {STATES.map((state) => (
          <option key={state} value={state}>
            {state}
          </option>
        ))}
      </select>
    </label>
  );
}

/** Limpa o formulário só depois de dar certo: num erro, o que foi digitado continua. */
function useResetOnDone(done?: boolean, state?: unknown) {
  const form = useRef<HTMLFormElement>(null);
  useEffect(() => {
    if (done) form.current?.reset();
  }, [done, state]);
  return form;
}

export function ReactivateForm({
  productId,
  grid,
  networkStatus,
}: {
  productId: string;
  grid: BranchRow[];
  /** Status padrão da rede: inativo, a rede aparece para reativar. */
  networkStatus: string | null;
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(reactivateProduct, {});
  const form = useResetOnDone(state.done, state);

  return (
    <form ref={form} action={action} onSubmit={keepValues(action)} className={styles.device}>
      <h3>Reativar</h3>
      <input type="hidden" name="productId" value={productId} />
      <div className={styles.inline}>
        {networkStatus === "inactive" && (
          <label className={styles.check}>
            <input type="checkbox" name="network" value="true" />
            Todas as filiais (as que têm status próprio voltam se marcadas)
          </label>
        )}
        {grid
          .filter((row) => row.status === "inactive")
          .map((row) => (
            <label key={row.branch_id} className={styles.check}>
              <input type="checkbox" name="branchIds" value={row.branch_id} />
              {row.branch_name}
            </label>
          ))}
      </div>
      <div className={styles.inline}>
        <label>
          Voltar para
          <select name="status" defaultValue="active">
            {Object.entries(STATUS_LABELS)
              .filter(([key]) => key !== "inactive")
              .map(([key, label]) => (
                <option key={key} value={key}>
                  {label}
                </option>
              ))}
            {/* Só para filiais: voltam a seguir a rede (que não pode estar inativa). */}
            <option value="network">Seguir o status padrão</option>
          </select>
        </label>
        <label>
          Motivo
          <ReasonInput place="product.status" required />
        </label>
        <label>
          Sua senha
          <input name="password" type="password" required maxLength={200} autoComplete="current-password" />
        </label>
        <button type="submit" disabled={pending}>
          Reativar
        </button>
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

export function AddPmcForm({ productId }: { productId: string }) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(addPmc, {});
  const form = useResetOnDone(state.done, state);

  return (
    <form ref={form} action={action} onSubmit={keepValues(action)} className={styles.stack}>
      <input type="hidden" name="productId" value={productId} />
      <div className={styles.inline}>
        <StateSelect required />
        <RegionSelect />
        <label>
          PMC
          <input name="value" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} required size={10} placeholder="0,00" />
        </label>
        <button type="submit" disabled={pending}>
          Adicionar PMC
        </button>
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

