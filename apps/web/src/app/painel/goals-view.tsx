"use client";

import { useRouter } from "next/navigation";
import { useActionState, useEffect, useState, useTransition } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "./painel.module.css";
import { Card } from "./dashboard-view";
import { ago, brl, fullDate, integer, percent, presets } from "./format";
import { type GoalState, saveGoal } from "./goals-actions";
import { GoalsDashboard, HoursDashboard } from "./types";
import { formatDecimalOnBlur, MONEY } from "../shell/decimal-field";

type Params = Record<string, string>;

const WEEKDAYS = ["", "Segunda", "Terça", "Quarta", "Quinta", "Sexta", "Sábado", "Domingo"];
const MONTHS = ["janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro", "novembro", "dezembro"];
const monthText = (iso: string) => `${MONTHS[Number(iso.slice(5, 7)) - 1]} de ${iso.slice(0, 4)}`;
const shiftMonth = (iso: string, delta: number) => {
  const date = new Date(`${iso.slice(0, 7)}-01T12:00:00Z`);
  date.setUTCMonth(date.getUTCMonth() + delta);
  return date.toISOString().slice(0, 7);
};
const money = (value: number | null) => (value === null ? "" : value.toFixed(2).replace(".", ","));

/** Campo da meta: muda ao sair do campo ou com Enter; vazio tira a meta. */
function GoalInput({ branchId, sellerId, month, value, label }: { branchId: string; sellerId?: string; month: string; value: number | null; label: string }) {
  const [state, action, pending] = useActionState<GoalState, FormData>(saveGoal, {});
  return (
    <form action={action} className={styles.goalForm}>
      <input type="hidden" name="branchId" value={branchId} />
      <input type="hidden" name="sellerId" value={sellerId ?? ""} />
      <input type="hidden" name="month" value={month} />
      <input
        name="amount"
        inputMode="decimal"
        defaultValue={money(value)}
        placeholder="sem meta"
        aria-label={label}
        size={10}
        disabled={pending}
        onBlur={(event) => {
          formatDecimalOnBlur(MONEY)(event);
          if (event.currentTarget.value !== money(value)) event.currentTarget.form?.requestSubmit();
        }}
      />
      {state.error && <ErrorNotice error={state.error} />}
    </form>
  );
}

function Bar({ pct, elapsedPct }: { pct: number | null; elapsedPct: number }) {
  const width = Math.max(0, Math.min(100, pct ?? 0));
  return (
    <span className={styles.goalBar} title={pct === null ? "Sem meta" : `${percent(pct)} da meta (o mês está em ${percent(elapsedPct)})`}>
      <span className={styles.goalFill} data-behind={pct !== null && pct < elapsedPct ? "true" : undefined} style={{ width: `${width}%` }} />
      <span className={styles.goalMark} style={{ left: `${Math.min(100, elapsedPct)}%` }} />
    </span>
  );
}

/** Mapa de calor: dia da semana × hora, pela média por dia do faturamento ou do número de vendas. */
function Heatmap({ data, measure }: { data: HoursDashboard; measure: "revenue" | "sales" }) {
  const hours = data.cells.map((c) => c.hour);
  if (hours.length === 0) return <p className={styles.hint}>Nenhuma venda no período.</p>;
  const from = Math.min(...hours);
  const to = Math.max(...hours);
  const span = Array.from({ length: to - from + 1 }, (_, i) => from + i);
  const per = (weekday: number) => Math.max(1, data.weekdays?.[String(weekday)] ?? 1);
  const value = (weekday: number, hour: number) => {
    const cell = data.cells.find((c) => c.weekday === weekday && c.hour === hour);
    return cell ? cell[measure] / per(weekday) : 0;
  };
  const max = Math.max(...data.cells.map((c) => c[measure] / per(c.weekday)), 0.0001);
  return (
    <div className={styles.tableWrap}>
      <table className={styles.heatmap}>
        <thead>
          <tr>
            <th />
            {span.map((hour) => (
              <th key={hour}>{hour}h</th>
            ))}
          </tr>
        </thead>
        <tbody>
          {[1, 2, 3, 4, 5, 6, 7].map((weekday) => (
            <tr key={weekday}>
              <th scope="row">{WEEKDAYS[weekday]}</th>
              {span.map((hour) => {
                const v = value(weekday, hour);
                const text = measure === "revenue" ? brl(Math.round(v * 100) / 100) : (Math.round(v * 10) / 10).toLocaleString("pt-BR");
                return (
                  <td key={hour} style={{ ["--heat" as string]: String(v / max) }} title={`${WEEKDAYS[weekday]}, ${hour}h: ${text} por dia`} />
                );
              })}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

export function GoalsView({ goals, hours, params, today }: { goals: GoalsDashboard; hours: HoursDashboard; params: Params; today: string }) {
  const router = useRouter();
  const [pending, startTransition] = useTransition();
  const [from, setFrom] = useState(hours.period.from);
  const [to, setTo] = useState(hours.period.to);
  const [measure, setMeasure] = useState<"revenue" | "sales">("revenue");
  const [now, setNow] = useState<number | null>(null);
  useEffect(() => {
    const first = setTimeout(() => setNow(Date.now()), 0);
    const timer = setInterval(() => setNow(Date.now()), 60_000);
    return () => {
      clearTimeout(first);
      clearInterval(timer);
    };
  }, []);
  const navigate = (changes: Record<string, string | null>) => {
    const query = new URLSearchParams(params);
    query.set("aba", "metas");
    for (const [key, value] of Object.entries(changes)) {
      if (value === null || value === "") query.delete(key);
      else query.set(key, value);
    }
    startTransition(() => router.replace(`/?${query.toString()}`, { scroll: false }));
  };
  const month = goals.month.slice(0, 7);
  const elapsedPct = goals.days > 0 ? (100 * goals.elapsed) / goals.days : 0;
  const t = goals.total;
  const canManage = goals.branches.some((b) => b.can_manage);

  return (
    <div className={styles.panel} data-pending={pending ? "true" : undefined}>
      <div className={styles.toolbar}>
        <div className={styles.presets}>
          <button type="button" className={styles.preset} onClick={() => navigate({ mes: shiftMonth(month, -1) })}>
            ← Mês anterior
          </button>
          <strong className={styles.monthName}>{monthText(goals.month)}</strong>
          <button type="button" className={styles.preset} onClick={() => navigate({ mes: shiftMonth(month, 1) })}>
            Próximo mês →
          </button>
          {month !== today.slice(0, 7) && (
            <button type="button" className={styles.preset} onClick={() => navigate({ mes: null })}>
              Mês atual
            </button>
          )}
        </div>
        <div className={styles.compare}>
          {goals.elapsed} de {goals.days} dias corridos ({percent(Math.round(elapsedPct * 10) / 10)} do mês).
          {params.vendedor ? " Com o filtro de vendedor da aba de vendas." : ""}
          <br />
          Dados atualizados {now === null ? "" : ago(goals.refreshed_at, now)} (a cada 15 minutos)
        </div>
      </div>

      <div className={styles.cards}>
        <Card label="Meta do mês" value={t.goal === null ? "sem meta" : brl(t.goal)} previous="—" delta={<span className={styles.delta} data-tone="flat">das filiais</span>} />
        <Card
          label="Atingido"
          focus
          value={brl(t.achieved)}
          extra={t.pct === null ? undefined : `${percent(t.pct)} da meta`}
          previous="—"
          delta={<Bar pct={t.pct} elapsedPct={elapsedPct} />}
        />
        <Card
          label="Projeção do mês"
          value={t.projection === null ? "—" : brl(t.projection)}
          extra="No ritmo de venda até agora"
          previous="—"
          delta={
            <span className={styles.delta} data-tone={t.goal === null || t.projection === null ? "flat" : t.projection >= t.goal ? "good" : "bad"}>
              {t.goal === null || t.projection === null ? "sem meta" : t.projection >= t.goal ? "bate a meta" : `falta ${brl(t.goal - t.projection)}`}
            </span>
          }
        />
        <Card
          label="Falta por dia"
          value={t.per_day_left === null ? "—" : brl(t.per_day_left)}
          extra={`para bater a meta nos ${goals.days - goals.elapsed} dias que faltam`}
          previous="—"
          delta={<span className={styles.delta} data-tone="flat">até o fim do mês</span>}
        />
      </div>

      <div className={styles.grid}>
        <section className={styles.block}>
          <div className={styles.blockHead}>
            <h2>Metas das filiais</h2>
            <p className={styles.hint}>{canManage ? "Digite a meta e saia do campo para salvar; vazio tira a meta." : "Só quem pode lançar metas muda os valores."}</p>
          </div>
          <div className={styles.tableWrap}>
            <table className={styles.table}>
              <thead>
                <tr>
                  <th>Filial</th>
                  <th>Meta</th>
                  <th>Atingido</th>
                  <th>%</th>
                  <th>Projeção</th>
                </tr>
              </thead>
              <tbody>
                {goals.branches.map((row) => (
                  <tr key={row.branch_id}>
                    <td>{row.name}</td>
                    <td>{row.can_manage ? <GoalInput branchId={row.branch_id} month={month} value={row.goal} label={`Meta de ${row.name}`} /> : brl(row.goal)}</td>
                    <td>{brl(row.achieved)}</td>
                    <td>
                      {percent(row.pct)}
                      <Bar pct={row.pct} elapsedPct={elapsedPct} />
                    </td>
                    <td>{brl(row.projection)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>

        <section className={styles.block}>
          <div className={styles.blockHead}>
            <h2>Vendedores</h2>
            <p className={styles.hint}>Quem tem meta no mês ou vendeu nele.</p>
          </div>
          {goals.sellers.length === 0 ? (
            <p className={styles.hint}>Nenhum vendedor com meta ou venda no mês.</p>
          ) : (
            <div className={styles.tableWrap}>
              <table className={styles.table}>
                <thead>
                  <tr>
                    <th>Vendedor</th>
                    <th>Meta</th>
                    <th>Atingido</th>
                    <th>%</th>
                    <th>Projeção</th>
                  </tr>
                </thead>
                <tbody>
                  {goals.sellers.map((row) => {
                    const manage = goals.branches.find((b) => b.branch_id === row.branch_id)?.can_manage;
                    return (
                      <tr key={`${row.branch_id}-${row.seller_id}`}>
                        <td>
                          {row.name ?? "—"}
                          <span className={styles.sub}>
                            {row.branch_name} · {integer(row.sales)} vendas
                          </span>
                        </td>
                        <td>
                          {manage ? (
                            <GoalInput branchId={row.branch_id} sellerId={row.seller_id} month={month} value={row.goal} label={`Meta de ${row.name ?? "vendedor"}`} />
                          ) : (
                            brl(row.goal)
                          )}
                        </td>
                        <td>{brl(row.achieved)}</td>
                        <td>
                          {percent(row.pct)}
                          <Bar pct={row.pct} elapsedPct={elapsedPct} />
                        </td>
                        <td>{brl(row.projection)}</td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          )}
        </section>

        <section className={styles.block}>
          <div className={styles.blockHead}>
            <h2>Vendas por dia da semana e hora</h2>
            <p className={styles.hint}>
              Média por dia de {fullDate(hours.period.from)} a {fullDate(hours.period.to)}. Mais escuro, mais movimento. Passe o mouse para ver o valor.
            </p>
          </div>
          <div className={styles.toolbar}>
            <div className={styles.presets}>
              {presets(today).filter((p) => p.id !== "hoje").map((preset) => (
                <button
                  key={preset.id}
                  type="button"
                  className={styles.preset}
                  aria-pressed={hours.period.from === preset.from && hours.period.to === preset.to}
                  onClick={() => navigate({ de: preset.from, ate: preset.to })}
                >
                  {preset.label}
                </button>
              ))}
            </div>
            <form
              className={styles.dates}
              onSubmit={(event) => {
                event.preventDefault();
                navigate({ de: from, ate: to });
              }}
            >
              <input type="date" aria-label="De" value={from} max={to} onChange={(event) => setFrom(event.target.value)} />
              até
              <input type="date" aria-label="Até" value={to} min={from} onChange={(event) => setTo(event.target.value)} />
              <button type="submit">Ver</button>
            </form>
            <div className={styles.presets}>
              <button type="button" className={styles.preset} aria-pressed={measure === "revenue"} onClick={() => setMeasure("revenue")}>
                Faturamento
              </button>
              <button type="button" className={styles.preset} aria-pressed={measure === "sales"} onClick={() => setMeasure("sales")}>
                Número de vendas
              </button>
            </div>
          </div>
          <Heatmap data={hours} measure={measure} />
        </section>
      </div>
    </div>
  );
}
