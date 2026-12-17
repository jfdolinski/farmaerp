"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../../error-notice";
import {
  addHoliday,
  ProductAbcState,
  recalculateProductAbc,
  removeCategoryRule,
  removeHoliday,
  saveBranchCalendar,
  saveCategoryRule,
  saveProductAbcSettings,
} from "./actions";
import { DAY_MODES, decimal, WEEK_FIELDS } from "./format";
import styles from "../../terminais/page.module.css";
import { formatDecimalOnBlur, MONEY } from "../../shell/decimal-field";

export interface ProductAbcSettingRow {
  branch_id: string;
  branch_name: string;
  period_days: number;
  a_min: string;
  b_min: string;
  c_min: string;
  d_min: string;
  a_interval_days: number;
  b_interval_days: number;
  c_interval_days: number;
  d_interval_days: number;
  a_ran_at: string | null;
  b_ran_at: string | null;
  c_ran_at: string | null;
  d_ran_at: string | null;
  a_count: number;
  b_count: number;
  c_count: number;
  d_count: number;
  period_from: string;
  period_to: string;
  working_days: string;
  calendar: Record<string, string>;
  can_manage: boolean;
}

export interface CategoryRuleRow {
  category_id: string;
  category_name: string;
  path: string;
  a_min: string | null;
  b_min: string | null;
  c_min: string | null;
  d_min: string | null;
}

const whole = (name: string, label: string, value: number, min: number, max: number) => (
  <label>
    {label}
    <input name={name} type="number" min={min} max={max} defaultValue={value} required style={{ width: "7em" }} />
  </label>
);

const amount = (name: string, label: string, value: string | null) => (
  <label>
    {label}
    <input
      name={name}
      inputMode="decimal"
      onBlur={formatDecimalOnBlur(MONEY)}
      pattern="[0-9]{1,6}([.,][0-9]{1,2})?"
      title="Número com até duas casas, como 10 ou 0,01"
      defaultValue={value === null ? "" : decimal(value)}
      required
      style={{ width: "7em" }}
    />
  </label>
);

/** Período, faixas e frequência de recálculo da filial. */
export function ProductAbcSettingsForm({ row }: { row: ProductAbcSettingRow }) {
  const [state, action, pending] = useActionState<ProductAbcState, FormData>(saveProductAbcSettings, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="branchId" value={row.branch_id} />
      <div className={styles.inline}>{whole("periodDays", "Dias para o cálculo", row.period_days, 7, 730)}</div>
      <p className={styles.hint}>Média mensal mínima de cada curva (quantidade vendida por mês). Abaixo da D, o produto fica sem curva.</p>
      <div className={styles.inline}>
        {amount("aMin", "Curva A a partir de", row.a_min)}
        {amount("bMin", "Curva B a partir de", row.b_min)}
        {amount("cMin", "Curva C a partir de", row.c_min)}
        {amount("dMin", "Curva D a partir de", row.d_min)}
      </div>
      <p className={styles.hint}>De quantos em quantos dias cada curva é recalculada.</p>
      <div className={styles.inline}>
        {whole("aIntervalDays", "Curva A (dias)", row.a_interval_days, 1, 365)}
        {whole("bIntervalDays", "Curva B (dias)", row.b_interval_days, 1, 365)}
        {whole("cIntervalDays", "Curva C (dias)", row.c_interval_days, 1, 365)}
        {whole("dIntervalDays", "Curva D (dias)", row.d_interval_days, 1, 365)}
      </div>
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Salvar parâmetros"}
        </button>
        {state.saved && <span role="status">Parâmetros salvos. Valem nos próximos recálculos.</span>}
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Recalcula as quatro curvas da filial agora. */
export function RecalculateProductsButton({ branchId }: { branchId: string }) {
  const [state, action, pending] = useActionState<ProductAbcState, FormData>(recalculateProductAbc, {});
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="branchId" value={branchId} />
      <button type="submit" disabled={pending}>
        {pending ? "Recalculando..." : "Recalcular agora"}
      </button>
      {state.changed !== undefined && (
        <span role="status">
          Pronto: {state.changed} {state.changed === 1 ? "produto mudou" : "produtos mudaram"} de curva.
        </span>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Expediente da filial em cada dia da semana e nos feriados. */
export function CalendarForm({ row }: { row: ProductAbcSettingRow }) {
  const [state, action, pending] = useActionState<ProductAbcState, FormData>(saveBranchCalendar, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="branchId" value={row.branch_id} />
      <div className={styles.inline}>
        {WEEK_FIELDS.map(({ field, label }) => (
          <label key={field}>
            {label}
            <select name={field} defaultValue={row.calendar[field] ?? "full"} disabled={!row.can_manage}>
              {DAY_MODES.map((mode) => (
                <option key={mode.value} value={mode.value}>
                  {mode.label}
                </option>
              ))}
            </select>
          </label>
        ))}
      </div>
      {row.can_manage && (
        <div className={styles.inline}>
          <button type="submit" disabled={pending}>
            {pending ? "Salvando..." : "Salvar expediente"}
          </button>
          {state.saved && <span role="status">Expediente salvo. Vale nos próximos recálculos.</span>}
        </div>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Feriado estadual ou municipal: desta filial ou de todas. */
export function HolidayForm({ branchId, branchName, year }: { branchId: string; branchName: string; year: number }) {
  const [state, action, pending] = useActionState<ProductAbcState, FormData>(addHoliday, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="branchId" value={branchId} />
      <div className={styles.inline}>
        <label>
          Dia
          <input name="day" type="date" min={`${year}-01-01`} max={`${year + 1}-12-31`} required />
        </label>
        <label>
          Nome
          <input name="name" maxLength={80} required placeholder="Ex.: Aniversário da cidade" />
        </label>
        <label>
          Vale para
          <select name="scope" defaultValue="branch">
            <option value="branch">{branchName}</option>
            <option value="group">Todas as filiais</option>
          </select>
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Incluindo..." : "Incluir feriado"}
        </button>
        {state.saved && <span role="status">Feriado incluído.</span>}
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

export function RemoveHolidayButton({ id, name }: { id: string; name: string }) {
  const [state, action, pending] = useActionState<ProductAbcState, FormData>(removeHoliday, {});
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="id" value={id} />
      <button type="submit" disabled={pending} aria-label={`Tirar o feriado ${name}`}>
        {pending ? "Tirando..." : "Tirar"}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Faixas próprias de uma subcategoria na filial. */
export function CategoryRuleForm({ branchId, options, defaults }: { branchId: string; options: CategoryRuleRow[]; defaults: ProductAbcSettingRow }) {
  const [state, action, pending] = useActionState<ProductAbcState, FormData>(saveCategoryRule, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="branchId" value={branchId} />
      <div className={styles.inline}>
        <label>
          Subcategoria
          <select name="categoryId" required defaultValue="">
            <option value="" disabled>
              Escolha
            </option>
            {options.map((option) => (
              <option key={option.category_id} value={option.category_id}>
                {option.path}
              </option>
            ))}
          </select>
        </label>
        {amount("aMin", "Curva A a partir de", defaults.a_min)}
        {amount("bMin", "Curva B a partir de", defaults.b_min)}
        {amount("cMin", "Curva C a partir de", defaults.c_min)}
        {amount("dMin", "Curva D a partir de", defaults.d_min)}
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Salvar exceção"}
        </button>
        {state.saved && <span role="status">Exceção salva. Vale nos próximos recálculos.</span>}
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

export function RemoveCategoryRuleButton({ branchId, categoryId, name }: { branchId: string; categoryId: string; name: string }) {
  const [state, action, pending] = useActionState<ProductAbcState, FormData>(removeCategoryRule, {});
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="branchId" value={branchId} />
      <input type="hidden" name="categoryId" value={categoryId} />
      <button type="submit" disabled={pending} aria-label={`Tirar a exceção de ${name}`}>
        {pending ? "Tirando..." : "Tirar"}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}
