"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useState, useTransition } from "react";
import styles from "./painel.module.css";
import { Card, Delta } from "./dashboard-view";
import { brl, change, compactBrl, dayMonth, fullDate, integer, percent, presets } from "./format";
import { FinanceDashboard, WeekAmount } from "./types";

type Params = Record<string, string>;

/** Barras das próximas 8 semanas (a vencer). */
function WeekBars({ weeks, label }: { weeks: WeekAmount[]; label: string }) {
  const width = 640;
  const height = 150;
  const pad = { top: 10, right: 8, bottom: 22, left: 56 };
  const max = Math.max(1, ...weeks.map((w) => w.amount));
  const slot = (width - pad.left - pad.right) / Math.max(1, weeks.length);
  const h = (v: number) => ((height - pad.top - pad.bottom) * v) / max;
  const base = height - pad.bottom;
  return (
    <svg className={styles.chart} viewBox={`0 0 ${width} ${height}`} role="img" aria-label={label}>
      <line className={styles.gridline} x1={pad.left} x2={width - pad.right} y1={base} y2={base} />
      <text className={styles.axis} x={pad.left - 6} y={pad.top + 8} textAnchor="end">
        {compactBrl(max)}
      </text>
      {weeks.map((w, i) => (
        <g key={w.from}>
          <rect className={styles.bar} x={pad.left + i * slot + slot * 0.2} width={slot * 0.6} y={base - h(w.amount)} height={h(w.amount)}>
            <title>{`${fullDate(w.from)} a ${fullDate(w.to)}: ${brl(w.amount)}`}</title>
          </rect>
          <text className={styles.axis} x={pad.left + i * slot + slot / 2} y={height - 6} textAnchor="middle">
            {dayMonth(w.from)}
          </text>
        </g>
      ))}
    </svg>
  );
}

export function FinanceView({ data, params, today }: { data: FinanceDashboard; params: Params; today: string }) {
  const router = useRouter();
  const [pending, startTransition] = useTransition();
  const [from, setFrom] = useState(data.period.from);
  const [to, setTo] = useState(data.period.to);
  const navigate = (changes: Record<string, string | null>) => {
    const query = new URLSearchParams(params);
    query.set("aba", "financeiro");
    for (const [key, value] of Object.entries(changes)) {
      if (value === null || value === "") query.delete(key);
      else query.set(key, value);
    }
    startTransition(() => router.replace(`/?${query.toString()}`, { scroll: false }));
  };
  const p = data.payables;
  const c = data.credit;
  const supplierName = params.fornecedor ? p?.suppliers.find((s) => s.key === params.fornecedor)?.label ?? "selecionado" : null;

  return (
    <div className={styles.panel} data-pending={pending ? "true" : undefined}>
      <div className={styles.toolbar}>
        <div className={styles.presets}>
          {presets(today).map((preset) => (
            <button
              key={preset.id}
              type="button"
              className={styles.preset}
              aria-pressed={data.period.from === preset.from && data.period.to === preset.to}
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
        <div className={styles.compare}>
          Pago, recebido e vencimentos de {fullDate(data.period.from)} a {fullDate(data.period.to)}, comparados com {fullDate(data.previous.from)} a{" "}
          {fullDate(data.previous.to)}. Em aberto e vencido: hoje. Dados de agora.
        </div>
      </div>

      {supplierName && (
        <div className={styles.chips}>
          <span className={styles.chip}>
            Fornecedor: {supplierName}
            <button type="button" aria-label="Tirar o filtro de fornecedor" onClick={() => navigate({ fornecedor: null })}>
              ×
            </button>
          </span>
        </div>
      )}

      {p && (
        <>
          <h2 className={styles.sectionTitle}>A pagar</h2>
          <div className={styles.cards}>
            <Card label="Em aberto" value={brl(p.open)} extra={`${integer(p.open_count)} títulos`} previous="—" delta={<span className={styles.delta} data-tone="flat">hoje</span>} />
            <Card
              label="Vencido"
              focus={p.overdue > 0}
              value={brl(p.overdue)}
              extra={`${integer(p.overdue_count)} títulos`}
              previous="—"
              delta={<span className={styles.delta} data-tone="flat">hoje</span>}
            />
            <Card label="Vence no período" value={brl(p.due.current)} previous={brl(p.due.previous)} delta={<Delta value={change(p.due.current, p.due.previous)} neutral />} />
            <Card
              label="Pago no período"
              value={brl(p.paid.current)}
              extra={`juros ${brl(p.paid.interest)} · descontos ${brl(p.paid.discount)}`}
              previous={brl(p.paid.previous)}
              delta={<Delta value={change(p.paid.current, p.paid.previous)} neutral />}
            />
          </div>
          <div className={styles.grid}>
            <section className={styles.block}>
              <div className={styles.blockHead}>
                <h2>A vencer nas próximas 8 semanas</h2>
                <Link href="/contas-a-pagar">Abrir contas a pagar</Link>
              </div>
              <WeekBars weeks={p.weeks} label="Títulos a vencer por semana" />
            </section>
            <section className={styles.block}>
              <div className={styles.blockHead}>
                <h2>Fornecedores em aberto</h2>
                <p className={styles.hint}>Clique para filtrar a aba pelo fornecedor.</p>
              </div>
              {p.suppliers.length === 0 ? (
                <p className={styles.hint}>Nada em aberto.</p>
              ) : (
                <div className={styles.tableWrap}>
                  <table className={styles.table}>
                    <thead>
                      <tr>
                        <th>Fornecedor</th>
                        <th>Em aberto</th>
                        <th>Vencido</th>
                        <th>Próximo vencimento</th>
                      </tr>
                    </thead>
                    <tbody>
                      {p.suppliers.map((row, index) => (
                        <tr
                          key={row.key ?? `sem-${index}`}
                          className={`${row.key ? styles.clickable : ""} ${row.key && row.key === params.fornecedor ? styles.selected : ""}`}
                          onClick={row.key ? () => navigate({ fornecedor: row.key === params.fornecedor ? null : row.key }) : undefined}
                        >
                          <td>
                            {row.label}
                            <span className={styles.sub}>{integer(row.titles)} títulos</span>
                          </td>
                          <td>{brl(row.open)}</td>
                          <td>{row.overdue > 0 ? brl(row.overdue) : "—"}</td>
                          <td>{row.next_due ? fullDate(row.next_due) : "—"}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </section>
          </div>
        </>
      )}

      {c && (
        <>
          <h2 className={styles.sectionTitle}>A receber do crediário</h2>
          <div className={styles.cards}>
            <Card label="Em aberto" value={brl(c.open)} previous="—" delta={<span className={styles.delta} data-tone="flat">hoje</span>} />
            <Card
              label="Vencido"
              focus={c.overdue > 0}
              value={brl(c.overdue)}
              extra={`${integer(c.overdue_customers)} clientes · ${percent(c.default_pct)} do aberto`}
              previous="—"
              delta={<span className={styles.delta} data-tone="flat">hoje</span>}
            />
            <Card label="Vence no período" value={brl(c.due.current)} previous={brl(c.due.previous)} delta={<Delta value={change(c.due.current, c.due.previous)} neutral />} />
            <Card
              label="Recebido no período"
              value={brl(c.received.current)}
              extra={`juros e multa ${brl(c.received.interest)}`}
              previous={brl(c.received.previous)}
              delta={<Delta value={change(c.received.current, c.received.previous)} />}
            />
          </div>
          <div className={styles.grid}>
            <section className={styles.block}>
              <div className={styles.blockHead}>
                <h2>Parcelas a vencer nas próximas 8 semanas</h2>
                <Link href="/crediario">Abrir o crediário</Link>
              </div>
              <WeekBars weeks={c.weeks} label="Parcelas do crediário a vencer por semana" />
            </section>
            <section className={styles.block}>
              <div className={styles.blockHead}>
                <h2>Clientes em atraso</h2>
                <p className={styles.hint}>Os que devem mais primeiro.</p>
              </div>
              {c.late.length === 0 ? (
                <p className={styles.hint}>Nenhum cliente em atraso.</p>
              ) : (
                <div className={styles.tableWrap}>
                  <table className={styles.table}>
                    <thead>
                      <tr>
                        <th>Cliente</th>
                        <th>Vencido</th>
                        <th>Parcelas</th>
                        <th>Atraso</th>
                      </tr>
                    </thead>
                    <tbody>
                      {c.late.map((row) => (
                        <tr key={row.customer_id}>
                          <td>
                            {row.name}
                            {row.document && <span className={styles.sub}>{row.document}</span>}
                          </td>
                          <td>{brl(row.overdue)}</td>
                          <td>{integer(row.installments)}</td>
                          <td>
                            {integer(row.days)} dias
                            <span className={styles.sub}>desde {fullDate(row.oldest_due)}</span>
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </section>
          </div>

          <h2 className={styles.sectionTitle}>Cashback</h2>
          <div className={styles.cards}>
            <Card label="Saldo dos clientes" value={brl(c.cashback.balance)} extra="A resgatar, na rede" previous="—" delta={<span className={styles.delta} data-tone="flat">hoje</span>} />
            <Card label="Gerado no período" value={brl(c.cashback.earned.current)} previous={brl(c.cashback.earned.previous)} delta={<Delta value={change(c.cashback.earned.current, c.cashback.earned.previous)} neutral />} />
            <Card label="Usado no período" value={brl(c.cashback.used.current)} previous={brl(c.cashback.used.previous)} delta={<Delta value={change(c.cashback.used.current, c.cashback.used.previous)} />} />
            <Card label="Vencido no período" value={brl(c.cashback.expired.current)} previous={brl(c.cashback.expired.previous)} delta={<Delta value={change(c.cashback.expired.current, c.cashback.expired.previous)} lowerIsBetter />} />
          </div>
        </>
      )}
    </div>
  );
}
