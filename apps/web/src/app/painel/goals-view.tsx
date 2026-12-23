"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useEffect, useState, useTransition } from "react";
import { INDICATORS, showValue } from "../cadastro-de-metas/goal-logic";
import styles from "./painel.module.css";
import { Card } from "./dashboard-view";
import { ago, brl, fullDate, percent, presets } from "./format";
import type { GoalIndicatorRow, GoalIndicators, GoalsDashboard, HoursDashboard } from "./types";

type Params = Record<string, string>;

const WEEKDAYS = ["", "Segunda", "Terça", "Quarta", "Quinta", "Sexta", "Sábado", "Domingo"];
const MONTHS = ["janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro", "outubro", "novembro", "dezembro"];
const monthText = (iso: string) => `${MONTHS[Number(iso.slice(5, 7)) - 1]} de ${iso.slice(0, 4)}`;
const shiftMonth = (iso: string, delta: number) => {
  const date = new Date(`${iso.slice(0, 7)}-01T12:00:00Z`);
  date.setUTCMonth(date.getUTCMonth() + delta);
  return date.toISOString().slice(0, 7);
};
const STATUS = { met: { text: "na meta", tone: "good" }, near: { text: "perto", tone: "flat" }, below: { text: "fora", tone: "bad" } } as const;

function Bar({ pct, elapsedPct }: { pct: number | null; elapsedPct: number }) {
  const width = Math.max(0, Math.min(100, pct ?? 0));
  return (
    <span className={styles.goalBar} title={pct === null ? "Sem meta" : `${percent(pct)} da meta (o mês está em ${percent(elapsedPct)})`}>
      <span className={styles.goalFill} data-behind={pct !== null && pct < elapsedPct ? "true" : undefined} style={{ width: `${width}%` }} />
      <span className={styles.goalMark} style={{ left: `${Math.min(100, elapsedPct)}%` }} />
    </span>
  );
}

/** Uma linha por filial ou vendedor e uma coluna por indicador: realizado, meta e situação. */
function IndicatorTable({ title, rows, elapsedPct, hint }: { title: string; rows: GoalIndicatorRow[]; elapsedPct: number; hint: string }) {
  if (rows.length === 0) return null;
  // Margem só vem para quem vê o custo.
  const columns = INDICATORS.filter((indicator) => rows.some((row) => row.indicators[indicator.id]));
  return (
    <section className={`${styles.block} ${styles.wide}`}>
      <div className={styles.blockHead}>
        <h2>{title}</h2>
        <p className={styles.hint}>{hint}</p>
      </div>
      <div className={styles.tableWrap}>
        <table className={styles.table}>
          <thead>
            <tr>
              <th>{rows[0].seller_id ? "Vendedor" : "Filial"}</th>
              {columns.map((indicator) => (
                <th key={indicator.id} title={indicator.about}>
                  {indicator.label}
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {rows.map((row) => (
              <tr key={`${row.branch_id}-${row.seller_id ?? ""}`}>
                <td>
                  {row.seller_id ? (row.seller_name ?? "—") : row.branch_name}
                  {row.seller_id && <span className={styles.sub}>{row.branch_name}</span>}
                </td>
                {columns.map((indicator) => {
                  const cell = row.indicators[indicator.id];
                  if (!cell) return <td key={indicator.id}>—</td>;
                  const status = cell.status && STATUS[cell.status];
                  return (
                    <td key={indicator.id}>
                      {cell.achieved === null ? "—" : showValue(indicator, cell.achieved)}
                      {status && (
                        <span className={`${styles.delta} ${styles.goalStatus}`} data-tone={status.tone}>
                          {status.text}
                        </span>
                      )}
                      <span className={styles.sub}>
                        {cell.goal === null ? "sem meta" : `meta ${showValue(indicator, cell.goal)}`}
                        {cell.pct !== null && ` · ${percent(cell.pct)}`}
                      </span>
                      {cell.pct !== null && <Bar pct={cell.pct} elapsedPct={elapsedPct} />}
                      {cell.goal !== null && cell.projection !== null && elapsedPct < 100 && (
                        <span className={styles.sub}>projeção {showValue(indicator, cell.projection)}</span>
                      )}
                    </td>
                  );
                })}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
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

export function GoalsView({ goals, indicators, hours, params, today }: { goals: GoalsDashboard; indicators: GoalIndicators; hours: HoursDashboard; params: Params; today: string }) {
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
  const branchRows = indicators.rows.filter((row) => row.seller_id === null);
  const sellerRows = indicators.rows.filter((row) => row.seller_id !== null);
  const goalsLink = `/cadastro-de-metas?${new URLSearchParams({ mes: month, ...(params.filial ? { filial: params.filial } : {}) }).toString()}`;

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
          {canManage && (
            <Link className={styles.preset} href={goalsLink}>
              Mudar metas
            </Link>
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
        <IndicatorTable
          title={branchRows.length === 1 ? "Metas da filial" : "Metas das filiais"}
          rows={branchRows}
          elapsedPct={elapsedPct}
          hint="Faturamento e número de vendas são avaliados pela projeção do mês; os outros, pela média até agora."
        />
        <IndicatorTable
          title="Metas dos vendedores"
          rows={sellerRows}
          elapsedPct={elapsedPct}
          hint="Quem tem meta no mês ou vendeu nele. Vendas importadas não têm vendedor."
        />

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
