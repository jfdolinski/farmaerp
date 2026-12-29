"use client";

import { type FormEvent, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import type { NamedOption } from "../regras/ui";
import { type DecimalPlaces, formatDecimalText, MONEY, PERCENT } from "../shell/decimal-field";
import { MultiPick } from "../shell/multi-pick";
import styles from "../terminais/page.module.css";
import { createCoupon, setCouponStatus } from "./coupon-actions";
import { COUPON_NAME_MAX, type CouponDraft, couponProblem, couponValue, dayText, money, ORIGINS } from "./coupons";
import { readDecimal } from "./format";
import own from "./coupons.module.css";

const EMPTY = {
  origin: "period",
  name: "",
  kind: "amount",
  value: "",
  minTotal: "",
  validTo: "",
  periodTotal: "",
  periodDays: "30",
  validityDays: "30",
  code: "",
  partnerName: "",
  commission: "",
  once: true,
};

/** Dia de hoje mais os dias da validade, para o exemplo do papel. */
function expiresOn(today: string, days: number): string {
  const [year, month, day] = today.split("-").map(Number);
  return new Date(Date.UTC(year, month - 1, day + days)).toISOString().slice(0, 10);
}

export function CouponForm({ branches, departments, today }: { branches: NamedOption[]; departments: NamedOption[]; today: string }) {
  const [fields, setFields] = useState({ ...EMPTY, validFrom: today });
  // Depois de salvar, as listas de lojas e departamentos recomeçam vazias.
  const [round, setRound] = useState(0);
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [saved, setSaved] = useState(false);
  const [pending, start] = useTransition();
  const set = (change: Partial<typeof fields>) => {
    setFields((current) => ({ ...current, ...change }));
    setProblem(null);
    setSaved(false);
  };
  /** Ao sair do campo, o valor com vírgula e duas casas. */
  const tidy = (field: "value" | "minTotal" | "periodTotal" | "commission", places: DecimalPlaces) =>
    setFields((current) => ({ ...current, [field]: formatDecimalText(current[field], places) }));
  const period = fields.origin === "period";
  const partner = fields.origin === "partner";
  const draft: CouponDraft = {
    ...fields,
    value: readDecimal(fields.value),
    minTotal: readDecimal(fields.minTotal),
    periodTotal: readDecimal(fields.periodTotal),
    periodDays: readDecimal(fields.periodDays),
    validityDays: readDecimal(fields.validityDays),
    commission: readDecimal(fields.commission),
  };

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const wrong = couponProblem(draft) ?? (fields.minTotal.trim() && draft.minTotal === null ? "A compra mínima não é um valor válido." : null);
    setProblem(wrong);
    if (wrong || draft.value === null) return;
    const picked = (name: string) => String(form.get(name) ?? "").split(",").filter(Boolean);
    const payload = {
      name: fields.name.trim(),
      origin: fields.origin,
      discountKind: fields.kind,
      discountValue: draft.value,
      minTotal: draft.minTotal,
      validFrom: fields.validFrom,
      validTo: fields.validTo || null,
      periodTotal: period ? draft.periodTotal : null,
      periodDays: period ? draft.periodDays : null,
      validityDays: period ? draft.validityDays : null,
      code: period ? null : fields.code.trim().toUpperCase(),
      partnerName: partner ? fields.partnerName.trim() : null,
      commissionPercent: partner ? draft.commission : null,
      oncePerCustomer: !period && fields.once,
      branchIds: picked("branches"),
      departmentIds: picked("departments"),
    };
    start(async () => {
      const result = await createCoupon(payload);
      setError(result.error);
      if (result.error) return;
      setFields({ ...EMPTY, origin: fields.origin, validFrom: today });
      setRound(round + 1);
      setSaved(true);
    });
  }

  return (
    <div className={own.columns}>
      <form onSubmit={submit} className={styles.stack}>
        <div className={styles.inline}>
          <label>
            Como o cliente recebe
            <select value={fields.origin} onChange={(event) => set({ origin: event.target.value })}>
              {ORIGINS.map((origin) => (
                <option key={origin.code} value={origin.code}>
                  {origin.label}
                </option>
              ))}
            </select>
          </label>
          <label>
            Nome do cupom
            <input required maxLength={COUPON_NAME_MAX} size={22} value={fields.name} onChange={(event) => set({ name: event.target.value })} />
          </label>
        </div>
        <p className={styles.hint}>{ORIGINS.find((origin) => origin.code === fields.origin)?.hint}</p>
        <div className={styles.inline}>
          {period ? (
            <>
              <label>
                Somar em compras (R$)
                <input inputMode="decimal" size={10} value={fields.periodTotal} onBlur={() => tidy("periodTotal", MONEY)} onChange={(event) => set({ periodTotal: event.target.value })} />
              </label>
              <label>
                Em quantos dias
                <input inputMode="numeric" size={5} maxLength={3} value={fields.periodDays} onChange={(event) => set({ periodDays: event.target.value })} />
              </label>
              <label>
                Validade do papel (dias)
                <input inputMode="numeric" size={5} maxLength={3} value={fields.validityDays} onChange={(event) => set({ validityDays: event.target.value })} />
              </label>
            </>
          ) : (
            <>
              {partner && (
                <label>
                  Divulgador
                  <input maxLength={100} size={26} value={fields.partnerName} onChange={(event) => set({ partnerName: event.target.value })} />
                </label>
              )}
              <label>
                Código
                <input maxLength={20} size={14} value={fields.code} onChange={(event) => set({ code: event.target.value.toUpperCase() })} />
              </label>
              {partner && (
                <label>
                  Comissão (%)
                  <input inputMode="decimal" size={7} value={fields.commission} onBlur={() => tidy("commission", PERCENT)} onChange={(event) => set({ commission: event.target.value })} />
                </label>
              )}
              <label className={styles.check}>
                <input type="checkbox" checked={fields.once} onChange={(event) => set({ once: event.target.checked })} />
                Um uso por cliente (pede o cliente na venda)
              </label>
            </>
          )}
        </div>
        <div className={styles.inline}>
          <label>
            Desconto em
            <select value={fields.kind} onChange={(event) => set({ kind: event.target.value })}>
              <option value="amount">Reais (R$)</option>
              <option value="percent">Percentual (%)</option>
            </select>
          </label>
          <label>
            Valor
            <input inputMode="decimal" size={8} value={fields.value} onBlur={() => tidy("value", MONEY)} onChange={(event) => set({ value: event.target.value })} />
          </label>
          <label>
            Compra mínima (R$)
            <input inputMode="decimal" size={10} value={fields.minTotal} onBlur={() => tidy("minTotal", MONEY)} onChange={(event) => set({ minTotal: event.target.value })} />
          </label>
        </div>
        <div className={styles.inline}>
          <label>
            Início
            <input type="date" required value={fields.validFrom} onChange={(event) => set({ validFrom: event.target.value })} />
          </label>
          <label>
            Fim (opcional)
            <input type="date" value={fields.validTo} onChange={(event) => set({ validTo: event.target.value })} />
          </label>
          <MultiPick key={`d${round}`} name="departments" label="Departamentos participantes" options={departments} initial={[]} allLabel="Todos os produtos" />
          <MultiPick key={`b${round}`} name="branches" label="Lojas" options={branches} initial={[]} allLabel="Todas as lojas" />
        </div>
        <p className={styles.hint}>
          O cupom desconta do valor final da venda, só nos produtos dos departamentos participantes
          {period ? ". São eles também que contam na soma das compras" : partner ? ". A comissão é sobre o que o cliente pagou por eles" : ""}. A compra mínima é a
          desses produtos, já com os outros descontos. Depois de salvo, o cupom não muda: para mudar, encerre e crie outro.
        </p>
        <div className={styles.actions}>
          <button type="submit" disabled={pending}>
            {pending ? "Salvando..." : "Salvar cupom"}
          </button>
        </div>
        {problem && (
          <p role="alert" className={styles.warning}>
            {problem}
          </p>
        )}
        <ErrorNotice error={error} />
        {saved && <p role="status">Cupom salvo.</p>}
      </form>
      {period ? (
        <div className={own.paper} aria-label="Exemplo do cupom impresso">
          <p>Você ganhou um cupom!</p>
          <p className={own.paperName}>{(fields.name.trim() || "Nome do cupom").toUpperCase()}</p>
          <p className={own.paperValue}>{draft.value ? couponValue(fields.kind, draft.value) : "—"}</p>
          <p>de desconto na próxima compra</p>
          <p className={own.paperStrong}>
            Válido até {draft.validityDays && Number.isInteger(draft.validityDays) && draft.validityDays <= 365 ? dayText(expiresOn(today, draft.validityDays)) : "—"}
          </p>
          <div className={own.bars} aria-hidden="true" />
          <p>K0000000000</p>
          {!!draft.minTotal && <p>Em compras a partir de {money(draft.minTotal)}</p>}
          <p>Vale uma única vez</p>
        </div>
      ) : (
        <p className={styles.hint}>Este cupom não é impresso: o cliente diz o código e o operador digita no pagamento.</p>
      )}
    </div>
  );
}

/** Pausar, voltar e encerrar. */
export function CouponActions({ id, name, status, printed }: { id: string; name: string; status: string; printed: boolean }) {
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, start] = useTransition();
  if (status === "ended") return null;
  const run = (action: "pause" | "resume" | "end") => {
    const kept = printed ? " Os que já foram impressos continuam valendo até a data do papel." : "";
    if (action === "end" && !window.confirm(`Encerrar o cupom ${name}? Ele não pode ser reaberto.${kept}`)) return;
    start(async () => setError((await setCouponStatus(id, action)).error));
  };
  return (
    <div className={styles.actions}>
      {status !== "expired" && (
        <button type="button" disabled={pending} onClick={() => run(status === "paused" ? "resume" : "pause")}>
          {status === "paused" ? "Voltar" : "Pausar"}
        </button>
      )}
      <button type="button" className={styles.danger} disabled={pending} onClick={() => run("end")}>
        Encerrar
      </button>
      <ErrorNotice error={error} />
    </div>
  );
}
