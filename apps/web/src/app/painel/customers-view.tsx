"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useEffect, useState, useTransition } from "react";
import styles from "./painel.module.css";
import { Card, Delta } from "./dashboard-view";
import { ago, brl, change, decimal, fullDate, integer, percent, points, presets } from "./format";
import { CustomersDashboard } from "./types";

type Params = Record<string, string>;

const CURVE_TEXT: Record<string, string> = {
  A: "Curva A: os que mais compram",
  B: "Curva B",
  C: "Curva C: os que menos compram",
};

export function CustomersView({ data, params, today }: { data: CustomersDashboard; params: Params; today: string }) {
  const router = useRouter();
  const [pending, startTransition] = useTransition();
  const [from, setFrom] = useState(data.period.from);
  const [to, setTo] = useState(data.period.to);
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
    query.set("aba", "clientes");
    for (const [key, value] of Object.entries(changes)) {
      if (value === null || value === "") query.delete(key);
      else query.set(key, value);
    }
    startTransition(() => router.replace(`/?${query.toString()}`, { scroll: false }));
  };
  const c = data.cards;
  const curveTotal = data.curves.reduce((sum, row) => sum + row.revenue, 0);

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
          {fullDate(data.period.from)} a {fullDate(data.period.to)}, comparado com {fullDate(data.previous.from)} a {fullDate(data.previous.to)}
          {params.vendedor || params.filial ? ". Com os filtros de filial e vendedor da aba de vendas." : "."}
          <br />
          Dados atualizados {now === null ? "" : ago(data.refreshed_at, now)} (a cada 15 minutos)
        </div>
      </div>

      <div className={styles.cards}>
        <Card
          label="Vendas com cliente"
          focus
          value={percent(c.identified_pct.current)}
          extra="Vendas em que o cliente foi identificado"
          previous={percent(c.identified_pct.previous)}
          delta={<Delta value={points(c.identified_pct.current, c.identified_pct.previous)} suffix=" p.p." />}
        />
        <Card label="Clientes ativos" value={integer(c.active.current)} extra="Compraram no período" previous={integer(c.active.previous)} delta={<Delta value={change(c.active.current, c.active.previous)} />} />
        <Card label="Novos" value={integer(c.new.current)} extra="Primeira compra na rede no período" previous={integer(c.new.previous)} delta={<Delta value={change(c.new.current, c.new.previous)} />} />
        <Card label="Recorrentes" value={integer(c.returning.current)} extra="Já tinham comprado antes" previous={integer(c.returning.previous)} delta={<Delta value={change(c.returning.current, c.returning.previous)} />} />
        <Card
          label="Sumidos"
          value={integer(c.lost.current)}
          extra="Compraram nos 90 dias antes e não voltaram"
          previous={integer(c.lost.previous)}
          delta={<Delta value={change(c.lost.current, c.lost.previous)} lowerIsBetter />}
        />
        <Card
          label="Ticket com cliente"
          value={brl(c.identified_ticket.current)}
          extra={`sem cliente: ${brl(c.anonymous_ticket.current)}`}
          previous={brl(c.identified_ticket.previous)}
          delta={<Delta value={change(c.identified_ticket.current, c.identified_ticket.previous)} />}
        />
        <Card
          label="Compras por cliente"
          value={decimal(c.purchases_per_customer.current)}
          previous={decimal(c.purchases_per_customer.previous)}
          delta={<Delta value={change(c.purchases_per_customer.current, c.purchases_per_customer.previous)} />}
        />
      </div>

      <div className={styles.grid}>
        <section className={styles.block}>
          <div className={styles.blockHead}>
            <h2>Curva ABC dos ativos</h2>
            <p className={styles.hint}>Pela curva de cada cliente na filial da compra.</p>
          </div>
          {data.curves.length === 0 ? (
            <p className={styles.hint}>Nenhum cliente ativo com curva calculada.</p>
          ) : (
            <div className={styles.tableWrap}>
              <table className={styles.table}>
                <thead>
                  <tr>
                    <th>Curva</th>
                    <th>Clientes</th>
                    <th>Faturamento</th>
                    <th>% do faturamento</th>
                  </tr>
                </thead>
                <tbody>
                  {data.curves.map((row) => (
                    <tr key={row.curve}>
                      <td>{CURVE_TEXT[row.curve] ?? row.curve}</td>
                      <td>{integer(row.customers)}</td>
                      <td>{brl(row.revenue)}</td>
                      <td>{percent(curveTotal > 0 ? Math.round((10000 * row.revenue) / curveTotal) / 100 : null)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>

        <section className={styles.block}>
          <div className={styles.blockHead}>
            <h2>Maiores clientes</h2>
            <p className={styles.hint}>Os 20 que mais compraram no período. Clique para abrir o cadastro.</p>
          </div>
          {data.tables.top.length === 0 ? (
            <p className={styles.hint}>Nenhuma venda com cliente no período.</p>
          ) : (
            <div className={styles.tableWrap}>
              <table className={styles.table}>
                <thead>
                  <tr>
                    <th>Cliente</th>
                    <th>Faturamento</th>
                    <th>Compras</th>
                    <th>Ticket</th>
                    <th>Antes</th>
                    <th>Última compra</th>
                  </tr>
                </thead>
                <tbody>
                  {data.tables.top.map((row, index) => (
                    <tr key={row.customer_id}>
                      <td>
                        <span className={styles.rank}>{index + 1}</span>
                        <Link href={`/clientes/${row.customer_id}`}>{row.name}</Link>
                        {row.document && <span className={styles.sub}>{row.document}</span>}
                      </td>
                      <td>{brl(row.revenue)}</td>
                      <td>{integer(row.sales)}</td>
                      <td>{brl(row.avg_ticket)}</td>
                      <td>
                        {brl(row.previous)}
                        <span className={styles.sub}>
                          <Delta value={change(row.revenue, row.previous)} />
                        </span>
                      </td>
                      <td>{fullDate(row.last_day)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>

        <section className={styles.block}>
          <div className={styles.blockHead}>
            <h2>Sumidos</h2>
            <p className={styles.hint}>Compraram nos 90 dias antes do período e não voltaram. Os que mais compravam primeiro: bons para um contato.</p>
          </div>
          {data.tables.lost.length === 0 ? (
            <p className={styles.hint}>Nenhum cliente sumido.</p>
          ) : (
            <div className={styles.tableWrap}>
              <table className={styles.table}>
                <thead>
                  <tr>
                    <th>Cliente</th>
                    <th>Comprava</th>
                    <th>Compras</th>
                    <th>Última compra</th>
                  </tr>
                </thead>
                <tbody>
                  {data.tables.lost.map((row) => (
                    <tr key={row.customer_id}>
                      <td>
                        <Link href={`/clientes/${row.customer_id}`}>{row.name}</Link>
                        {row.phone && <span className={styles.sub}>{row.phone}</span>}
                      </td>
                      <td>{brl(row.before_revenue)}</td>
                      <td>{integer(row.before_sales)}</td>
                      <td>
                        {fullDate(row.last_day)}
                        <span className={styles.sub}>há {integer(row.days)} dias</span>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>
      </div>
    </div>
  );
}
