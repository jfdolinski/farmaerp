"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useEffect, useMemo, useState, useTransition } from "react";
import styles from "./painel.module.css";
import {
  ago,
  brl,
  change,
  compactBrl,
  COMPARISONS,
  dayMonth,
  decimal,
  fullDate,
  integer,
  PAYMENT_LABELS,
  percent,
  points,
  presets,
} from "./format";
import { AlertsView, CalendarView } from "./calendar-view";
import { WeatherSalesView, WeatherView } from "./weather-view";
import { InsightsView, WhyView } from "./insights-view";
import { PaceView } from "./pace-view";
import { Calendar, Dashboard, Extremes, FilterParam, FILTERS, Insights, Pace, Row, SalesAlerts, SellerRow, Weather, WeatherSales } from "./types";

type Params = Record<string, string>;
type Tone = "good" | "bad" | "flat";

/** Seta e cor da variação. [lowerIsBetter]: desconto, devoluções, cancelamentos, vendas de um item; [neutral]: sem cor (compras). */
export function Delta({ value, suffix = "%", lowerIsBetter = false, neutral = false }: { value: number | null; suffix?: string; lowerIsBetter?: boolean; neutral?: boolean }) {
  if (value === null || !Number.isFinite(value)) return <span className={styles.delta} data-tone="flat">sem comparação</span>;
  const rounded = Math.round(value * 10) / 10;
  const tone: Tone = rounded === 0 || neutral ? "flat" : (rounded > 0) !== lowerIsBetter ? "good" : "bad";
  const arrow = rounded > 0 ? "▲" : rounded < 0 ? "▼" : "■";
  return (
    <span className={styles.delta} data-tone={tone}>
      {arrow} {decimal(Math.abs(rounded))}
      {suffix}
    </span>
  );
}

export function Card({
  label,
  value,
  previous,
  delta,
  focus,
  extra,
}: {
  label: string;
  value: string;
  previous: string;
  delta: React.ReactNode;
  focus?: boolean;
  extra?: string;
}) {
  return (
    <div className={styles.card} data-focus={focus ? "true" : undefined}>
      <span className={styles.cardLabel}>{label}</span>
      <span className={styles.cardValue}>{value}</span>
      {extra && <span className={styles.hint}>{extra}</span>}
      <span className={styles.cardFoot}>
        {delta}
        <span>antes: {previous}</span>
      </span>
    </div>
  );
}

/** Linha do período e linha tracejada do anterior, dia a dia. */
function LineChart({ points: data, label }: { points: { day: string; current: number; previous: number }[]; label: string }) {
  const width = 640;
  const height = 200;
  const pad = { top: 12, right: 12, bottom: 24, left: 56 };
  const max = Math.max(1, ...data.map((p) => Math.max(p.current, p.previous)));
  const x = (i: number) => pad.left + (data.length <= 1 ? (width - pad.left - pad.right) / 2 : (i * (width - pad.left - pad.right)) / (data.length - 1));
  const y = (v: number) => pad.top + (height - pad.top - pad.bottom) * (1 - v / max);
  const line = (key: "current" | "previous") => data.map((p, i) => `${i === 0 ? "M" : "L"}${x(i).toFixed(1)},${y(p[key]).toFixed(1)}`).join(" ");
  const area = `${line("current")} L${x(data.length - 1).toFixed(1)},${y(0)} L${x(0).toFixed(1)},${y(0)} Z`;
  const ticks = [0, 0.5, 1].map((f) => max * f);
  const labels = data.length <= 1 ? [0] : [0, Math.floor((data.length - 1) / 2), data.length - 1];
  return (
    <svg className={styles.chart} viewBox={`0 0 ${width} ${height}`} role="img" aria-label={label}>
      {ticks.map((t) => (
        <g key={t}>
          <line className={styles.gridline} x1={pad.left} x2={width - pad.right} y1={y(t)} y2={y(t)} />
          <text className={styles.axis} x={pad.left - 6} y={y(t) + 4} textAnchor="end">
            {compactBrl(t)}
          </text>
        </g>
      ))}
      {data.length > 0 && <path className={styles.area} d={area} />}
      <path className={styles.previous} d={line("previous")} />
      <path className={styles.current} d={line("current")} />
      {data.map((p, i) => (
        <circle key={p.day} cx={x(i)} cy={y(p.current)} r={data.length > 40 ? 0 : 2.5} fill="var(--brand)">
          <title>{`${fullDate(p.day)}: ${brl(p.current)} (antes: ${brl(p.previous)})`}</title>
        </circle>
      ))}
      {labels.map((i) => (
        <text key={i} className={styles.axis} x={x(i)} y={height - 6} textAnchor="middle">
          {data[i] ? dayMonth(data[i].day) : ""}
        </text>
      ))}
    </svg>
  );
}

/** Barras do dia (período) com a barra clara do dia correspondente do anterior. */
function BarChart({ points: data, label }: { points: { day: string; current: number; previous: number }[]; label: string }) {
  const width = 640;
  const height = 160;
  const pad = { top: 10, right: 8, bottom: 22, left: 56 };
  const max = Math.max(1, ...data.map((p) => Math.max(p.current, p.previous)));
  const slot = (width - pad.left - pad.right) / Math.max(1, data.length);
  const h = (v: number) => ((height - pad.top - pad.bottom) * v) / max;
  const base = height - pad.bottom;
  const labels = data.length <= 1 ? [0] : [0, Math.floor((data.length - 1) / 2), data.length - 1];
  return (
    <svg className={styles.chart} viewBox={`0 0 ${width} ${height}`} role="img" aria-label={label}>
      <line className={styles.gridline} x1={pad.left} x2={width - pad.right} y1={base} y2={base} />
      <text className={styles.axis} x={pad.left - 6} y={pad.top + 8} textAnchor="end">
        {compactBrl(max)}
      </text>
      {data.map((p, i) => (
        <g key={p.day}>
          <rect className={styles.barPrevious} x={pad.left + i * slot + slot * 0.15} width={slot * 0.7} y={base - h(p.previous)} height={h(p.previous)} />
          <rect className={styles.bar} x={pad.left + i * slot + slot * 0.3} width={slot * 0.4} y={base - h(p.current)} height={h(p.current)}>
            <title>{`${fullDate(p.day)}: ${brl(p.current)} (antes: ${brl(p.previous)})`}</title>
          </rect>
        </g>
      ))}
      {labels.map((i) => (
        <text key={i} className={styles.axis} x={pad.left + i * slot + slot / 2} y={height - 6} textAnchor="middle">
          {data[i] ? dayMonth(data[i].day) : ""}
        </text>
      ))}
    </svg>
  );
}

/** Tabela simples (produto, categoria, fabricante, filial, fornecedor): clicar filtra o painel. */
export function RowTable({
  title,
  rows,
  active,
  onPick,
  money = true,
  hint,
}: {
  title: string;
  rows: Row[];
  active: string | undefined;
  onPick: (key: string | null) => void;
  money?: boolean;
  hint?: string;
}) {
  return (
    <section className={styles.block}>
      <div className={styles.blockHead}>
        <h2>{title}</h2>
        {hint && <p className={styles.hint}>{hint}</p>}
      </div>
      {rows.length === 0 ? (
        <p className={styles.hint}>Nada no período.</p>
      ) : (
        <div className={styles.tableWrap}>
          <table className={styles.table}>
            <thead>
              <tr>
                <th>Nome</th>
                <th>Período</th>
                <th>Antes</th>
                <th>Variação</th>
              </tr>
            </thead>
            <tbody>
              {rows.map((row, index) => (
                <tr
                  key={row.key ?? `sem-${index}`}
                  className={`${row.key ? styles.clickable : ""} ${row.key && row.key === active ? styles.selected : ""}`}
                  onClick={row.key ? () => onPick(row.key === active ? null : row.key) : undefined}
                  title={row.key ? (row.key === active ? "Tirar o filtro" : "Filtrar o painel por este") : undefined}
                >
                  <td>
                    <span className={styles.rank}>{index + 1}</span>
                    {row.label}
                    {row.quantity !== undefined && <span className={styles.sub}>{decimal(row.quantity)} unidades</span>}
                  </td>
                  <td>{money ? brl(row.current) : integer(row.current)}</td>
                  <td>{money ? brl(row.previous) : integer(row.previous)}</td>
                  <td>
                    <Delta value={change(row.current, row.previous)} />
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}

/** Produtos vendidos abaixo do custo: o preço e o custo por unidade lado a lado mostram o fracionamento errado. */
function NegativeMarginTable({ data }: { data: NonNullable<Dashboard["negative_margin"]> }) {
  return (
    <section id="margem-negativa" className={`${styles.block} ${styles.wide}`}>
      <div className={styles.blockHead}>
        <h2>Produtos com margem negativa</h2>
        <p className={styles.hint}>
          {data.count > 0 &&
            `${integer(data.count)} ${data.count === 1 ? "produto" : "produtos"}, ${brl(data.margin)} no total${data.count > data.rows.length ? ` (os ${data.rows.length} piores)` : ""}. `}
          Custo unitário perto do preço da caixa costuma ser fracionamento errado na entrada: corrija na Manutenção de notas, e a
          margem das vendas é refeita em até 15 minutos.
        </p>
      </div>
      {data.rows.length === 0 ? (
        <p className={styles.hint}>Nenhum produto vendido abaixo do custo no período.</p>
      ) : (
        <div className={styles.tableWrap}>
          <table className={styles.table}>
            <thead>
              <tr>
                <th>Produto</th>
                <th>Quantidade</th>
                <th>Preço unitário</th>
                <th>Custo unitário</th>
                <th>Venda</th>
                <th>Custo</th>
                <th>Margem</th>
                <th>Margem %</th>
              </tr>
            </thead>
            <tbody>
              {data.rows.map((row, index) => (
                <tr key={row.product_id}>
                  <td className={styles.productCell}>
                    <span className={styles.rank}>{index + 1}</span>
                    <Link href={`/produtos/${row.product_id}`}>{row.label}</Link>
                  </td>
                  <td>{decimal(row.quantity)}</td>
                  <td>{brl(row.unit_price)}</td>
                  <td>{brl(row.unit_cost)}</td>
                  <td>{brl(row.revenue)}</td>
                  <td>{brl(row.cost)}</td>
                  <td>{brl(row.margin)}</td>
                  <td>{percent(row.margin_pct)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}

type SellerSort = "label" | "current" | "goal_pct" | "sales" | "avg_ticket" | "items_per_sale" | "single" | "single_pct";

const SELLER_COLUMNS: { id: SellerSort; label: string }[] = [
  { id: "label", label: "Vendedor" },
  { id: "current", label: "Faturamento" },
  { id: "goal_pct", label: "Meta" },
  { id: "sales", label: "Vendas" },
  { id: "avg_ticket", label: "Ticket médio" },
  { id: "items_per_sale", label: "Itens por venda" },
  { id: "single", label: "Vendas de 1 item" },
  { id: "single_pct", label: "% de 1 item" },
];

/** Vendedores com o ranking por qualquer coluna; clicar no vendedor filtra o painel e mostra as vendas de 1 item dele. */
function SellerTable({
  rows,
  active,
  onPick,
  sort,
  onSort,
}: {
  rows: SellerRow[];
  active: string | undefined;
  onPick: (key: string | null) => void;
  sort: { by: SellerSort; desc: boolean };
  onSort: (by: SellerSort) => void;
}) {
  const sorted = useMemo(() => {
    const value = (row: SellerRow) => (sort.by === "label" ? row.label : (row[sort.by] ?? -Infinity));
    return [...rows].sort((a, b) => {
      const va = value(a);
      const vb = value(b);
      const order = typeof va === "string" ? va.localeCompare(String(vb), "pt-BR") : (va as number) - (vb as number);
      return sort.desc ? -order : order;
    });
  }, [rows, sort]);
  return (
    <section className={`${styles.block} ${styles.wide}`}>
      <div className={styles.blockHead}>
        <h2>Vendedores</h2>
        <p className={styles.hint}>
          Venda de 1 item: a venda com um produto só (o vendedor não sugeriu outro). Meta: a do mês, proporcional aos dias do
          período. Clique no título para ordenar e no vendedor para ver as vendas dele.
        </p>
      </div>
      {rows.length === 0 ? (
        <p className={styles.hint}>Nenhuma venda no período.</p>
      ) : (
        <div className={styles.tableWrap}>
          <table className={styles.table}>
            <thead>
              <tr>
                {SELLER_COLUMNS.map((column) => (
                  <th key={column.id}>
                    <button
                      type="button"
                      className={styles.sort}
                      aria-pressed={sort.by === column.id}
                      onClick={() => onSort(column.id)}
                    >
                      {column.label}
                      {sort.by === column.id ? (sort.desc ? " ▼" : " ▲") : ""}
                    </button>
                  </th>
                ))}
              </tr>
            </thead>
            <tbody>
              {sorted.map((row, index) => (
                <tr
                  key={row.key ?? `sem-${index}`}
                  className={`${row.key ? styles.clickable : ""} ${row.key && row.key === active ? styles.selected : ""}`}
                  onClick={row.key ? () => onPick(row.key === active ? null : row.key) : undefined}
                >
                  <td>
                    <span className={styles.rank}>{index + 1}</span>
                    {row.label}
                  </td>
                  <td>
                    {brl(row.current)}
                    <span className={styles.sub}>
                      <Delta value={change(row.current, row.previous)} />
                    </span>
                  </td>
                  <td>
                    {row.goal === null ? (
                      <span className={styles.hint}>sem meta</span>
                    ) : (
                      <>
                        {percent(row.goal_pct)}
                        <span className={styles.sub}>de {brl(row.goal)}</span>
                      </>
                    )}
                  </td>
                  <td>
                    {integer(row.sales)}
                    <span className={styles.sub}>antes {integer(row.previous_sales)}</span>
                  </td>
                  <td>
                    {brl(row.avg_ticket)}
                    <span className={styles.sub}>
                      <Delta value={change(row.avg_ticket, row.previous_avg_ticket)} />
                    </span>
                  </td>
                  <td>
                    {decimal(row.items_per_sale)}
                    <span className={styles.sub}>
                      <Delta value={change(row.items_per_sale, row.previous_items_per_sale)} />
                    </span>
                  </td>
                  <td>
                    {integer(row.single)}
                    <span className={styles.sub}>antes {integer(row.previous_single)}</span>
                  </td>
                  <td>
                    {percent(row.single_pct)}
                    <span className={styles.sub}>
                      <Delta value={points(row.single_pct, row.previous_single_pct)} suffix=" p.p." lowerIsBetter />
                    </span>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}

/** Período escolhido à mão (de, até). */
function DatesForm({ period, onPick }: { period: { from: string; to: string }; onPick: (from: string, to: string) => void }) {
  const [from, setFrom] = useState(period.from);
  const [to, setTo] = useState(period.to);
  return (
    <form
      className={styles.dates}
      onSubmit={(event) => {
        event.preventDefault();
        onPick(from, to);
      }}
    >
      <input type="date" aria-label="De" value={from} max={to} onChange={(event) => setFrom(event.target.value)} />
      até
      <input type="date" aria-label="Até" value={to} min={from} onChange={(event) => setTo(event.target.value)} />
      <button type="submit">Ver</button>
    </form>
  );
}

/** Melhor com melhor: o melhor dia, o típico e o pior do período ao lado dos da comparação. */
function ExtremesCards({ current, previous }: { current: Extremes; previous: Extremes | null }) {
  const day = (point: { day: string; revenue: number } | null | undefined) => (point ? `${brl(point.revenue)} (${dayMonth(point.day)})` : "—");
  return (
    <section className={styles.block}>
      <div className={styles.blockHead}>
        <h2>Melhor com melhor</h2>
        <p className={styles.hint}>Entre os dias com venda; o dia de hoje, pela metade, não conta para o pior nem para o típico.</p>
      </div>
      <div className={styles.cards}>
        <Card
          label="Melhor dia"
          value={brl(current.best?.revenue)}
          extra={current.best ? fullDate(current.best.day) : undefined}
          previous={day(previous?.best)}
          delta={<Delta value={change(current.best?.revenue, previous?.best?.revenue)} />}
        />
        <Card
          label="Dia típico"
          value={brl(current.typical)}
          extra={`mediana de ${integer(current.days)} ${current.days === 1 ? "dia" : "dias"} com venda`}
          previous={brl(previous?.typical)}
          delta={<Delta value={change(current.typical, previous?.typical)} />}
        />
        <Card
          label="Pior dia"
          value={brl(current.worst?.revenue)}
          extra={current.worst ? fullDate(current.worst.day) : undefined}
          previous={day(previous?.worst)}
          delta={<Delta value={change(current.worst?.revenue, previous?.worst?.revenue)} />}
        />
      </div>
    </section>
  );
}

export function DashboardView({
  data,
  pace,
  insights,
  calendar,
  weather,
  weatherSales,
  alerts,
  params,
  today,
}: {
  data: Dashboard;
  pace: Pace | null;
  insights: Insights | null;
  calendar: Calendar | null;
  weather: Weather | null;
  weatherSales: WeatherSales | null;
  alerts: SalesAlerts | null;
  params: Params;
  today: string;
}) {
  const router = useRouter();
  const [pending, startTransition] = useTransition();
  const [now, setNow] = useState<number | null>(null);
  const initialSort = (params.ordem ?? "single_pct:desc").split(":");
  const [sort, setSort] = useState<{ by: SellerSort; desc: boolean }>({
    by: (SELLER_COLUMNS.some((c) => c.id === initialSort[0]) ? initialSort[0] : "single_pct") as SellerSort,
    desc: initialSort[1] !== "asc",
  });
  useEffect(() => {
    const tick = () => setNow(Date.now());
    const first = setTimeout(tick, 0);
    const timer = setInterval(tick, 60_000);
    return () => {
      clearTimeout(first);
      clearInterval(timer);
    };
  }, []);

  /** Muda o endereço (o painel se refaz no servidor com os filtros novos). */
  const navigate = (changes: Record<string, string | null>) => {
    const query = new URLSearchParams(params);
    for (const [key, value] of Object.entries(changes)) {
      if (value === null || value === "") query.delete(key);
      else query.set(key, value);
    }
    startTransition(() => router.replace(`/?${query.toString()}`, { scroll: false }));
  };
  const pick = (param: FilterParam) => (key: string | null) => navigate({ [param]: key });
  const changeSort = (by: SellerSort) => {
    const next = { by, desc: sort.by === by ? !sort.desc : by !== "label" };
    setSort(next);
    const query = new URLSearchParams(params);
    query.set("ordem", `${next.by}:${next.desc ? "desc" : "asc"}`);
    window.history.replaceState(null, "", `/?${query.toString()}`);
  };

  const labelOf = (param: FilterParam, key: string): string => {
    const lists: Record<FilterParam, Row[]> = {
      filial: data.tables.branches,
      vendedor: data.tables.sellers,
      categoria: data.tables.categories,
      fabricante: data.tables.manufacturers,
      produto: data.tables.products,
      fornecedor: data.tables.suppliers,
      pagamento: [],
    };
    if (param === "pagamento") return PAYMENT_LABELS[key] ?? key;
    return lists[param].find((row) => row.key === key)?.label ?? "selecionado";
  };
  const active = FILTERS.filter(([param]) => params[param]);
  const c = data.cards;
  const daily = data.daily ?? [];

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
        {/* A chave refaz os campos quando o período muda por um atalho. */}
        <DatesForm key={`${data.period.from}:${data.period.to}`} period={data.period} onPick={(from, to) => navigate({ de: from, ate: to })} />
        <div className={styles.compare}>
          {fullDate(data.period.from)} a {fullDate(data.period.to)},{" "}
          {data.previous.from && data.previous.to
            ? `comparado com ${fullDate(data.previous.from)}${data.previous.to === data.previous.from ? "" : ` a ${fullDate(data.previous.to)}`}`
            : "sem dia para comparar"}
          {data.compare.cut && data.compare.cut_day ? ` (${dayMonth(data.compare.cut_day)} só até as ${data.compare.cut})` : ""}
          <br />
          Dados atualizados {now === null ? "" : ago(data.refreshed_at, now)} (a cada 15 minutos)
        </div>
      </div>

      <div className={styles.chips}>
        <label className={styles.toggle}>
          Comparar com
          <select
            value={COMPARISONS.find(([, api]) => api === data.compare.requested)?.[0] ?? COMPARISONS[0][0]}
            onChange={(event) => navigate({ comp: event.target.value === COMPARISONS[0][0] ? null : event.target.value })}
          >
            {COMPARISONS.map(([param, , name]) => (
              <option key={param} value={param}>
                {name}
              </option>
            ))}
          </select>
        </label>
        <label className={styles.toggle} title="Quando o período termina hoje, o dia de comparação de hoje entra só até a hora da última atualização.">
          <input type="checkbox" checked={params.hora !== "0"} onChange={(event) => navigate({ hora: event.target.checked ? null : "0" })} />
          Até a mesma hora
        </label>
        <label className={styles.toggle} title="Tira dos dois lados as filiais que ainda não vendiam no começo da comparação.">
          <input type="checkbox" checked={data.same_stores.on} onChange={(event) => navigate({ lojas: event.target.checked ? "1" : null })} />
          Mesmas lojas
        </label>
        <label className={styles.toggle}>
          <input type="checkbox" checked={data.single} onChange={(event) => navigate({ um: event.target.checked ? "1" : null })} />
          Só vendas de 1 item
        </label>
        <label className={styles.toggle}>
          Origem
          <select
            value={data.origin === "system" ? "sistema" : data.origin === "import" ? "importadas" : ""}
            onChange={(event) => navigate({ origem: event.target.value || null })}
          >
            <option value="">Todas</option>
            <option value="sistema">Do sistema</option>
            <option value="importadas">Notas importadas</option>
          </select>
        </label>
        {active.map(([param, , name]) => (
          <span key={param} className={styles.chip}>
            {name}: {labelOf(param, params[param])}
            <button type="button" aria-label={`Tirar o filtro de ${name.toLowerCase()}`} onClick={() => navigate({ [param]: null })}>
              ×
            </button>
          </span>
        ))}
        {(active.length > 0 || data.single || data.origin || data.same_stores.on) && (
          <button
            type="button"
            className={styles.preset}
            onClick={() => navigate(Object.fromEntries([...FILTERS.map(([p]) => [p, null]), ["um", null], ["origem", null], ["lojas", null]]))}
          >
            Limpar filtros
          </button>
        )}
      </div>

      {(data.compare.mode !== data.compare.requested || data.notes.length > 0 || data.same_stores.excluded.length > 0) && (
        <p className={styles.hint}>
          {data.same_stores.excluded.length > 0 && `Mesmas lojas: ${data.same_stores.excluded.join(", ")} ficou de fora por ser nova na comparação. `}
          {data.compare.mode !== data.compare.requested && "O mesmo dia útil vale para período dentro de um mês: este foi comparado pelo dia da semana. "}
          {data.notes.length > 0 &&
            `Dias fora do comum: ${data.notes
              .slice(0, 6)
              .map((note) => `${dayMonth(note.day)} ${note.label}${note.previous ? " (na comparação)" : ""}`)
              .join(", ")}${data.notes.length > 6 ? ` e mais ${data.notes.length - 6}` : ""}.`}
        </p>
      )}

      {data.can_sales && alerts && <AlertsView alerts={alerts} branch={params.filial} />}
      <div className={styles.cards}>
        {data.can_sales && (
          <>
            <Card label="Faturamento" value={brl(c.revenue.current)} previous={brl(c.revenue.previous)} delta={<Delta value={change(c.revenue.current, c.revenue.previous)} />} />
            <Card label="Vendas" value={integer(c.sales.current)} previous={integer(c.sales.previous)} delta={<Delta value={change(c.sales.current, c.sales.previous)} />} />
            <Card
              label="Vendas de 1 item"
              focus
              value={integer(c.single_item.current)}
              extra={`${percent(c.single_item.current_pct)} das vendas`}
              previous={`${integer(c.single_item.previous)} (${percent(c.single_item.previous_pct)})`}
              delta={<Delta value={points(c.single_item.current_pct, c.single_item.previous_pct)} suffix=" p.p." lowerIsBetter />}
            />
            <Card label="Ticket médio" value={brl(c.avg_ticket.current)} previous={brl(c.avg_ticket.previous)} delta={<Delta value={change(c.avg_ticket.current, c.avg_ticket.previous)} />} />
            <Card label="Itens por venda" value={decimal(c.items_per_sale.current)} previous={decimal(c.items_per_sale.previous)} delta={<Delta value={change(c.items_per_sale.current, c.items_per_sale.previous)} />} />
            <Card label="Desconto" value={percent(c.discount_pct.current)} previous={percent(c.discount_pct.previous)} delta={<Delta value={points(c.discount_pct.current, c.discount_pct.previous)} suffix=" p.p." lowerIsBetter />} />
            {c.margin && (
              <Card
                label="Margem bruta"
                value={brl(c.margin.current)}
                extra={`${percent(c.margin.current_pct)} · ${percent(c.margin.coverage_pct)} das vendas com custo`}
                previous={`${brl(c.margin.previous)} (${percent(c.margin.previous_pct)})`}
                delta={<Delta value={points(c.margin.current_pct, c.margin.previous_pct)} suffix=" p.p." />}
              />
            )}
            <Card label="Devoluções" value={brl(c.returns.current)} previous={brl(c.returns.previous)} delta={<Delta value={change(c.returns.current, c.returns.previous)} lowerIsBetter />} />
            <Card
              label="Cancelamentos"
              value={integer(c.canceled.current)}
              extra={brl(c.canceled.current_value)}
              previous={`${integer(c.canceled.previous)} (${brl(c.canceled.previous_value)})`}
              delta={<Delta value={change(c.canceled.current, c.canceled.previous)} lowerIsBetter />}
            />
          </>
        )}
        {data.can_purchases && (
          <Card
            label="Compras lançadas"
            value={brl(c.purchases.current)}
            extra={`${integer(c.invoices.current)} notas`}
            previous={brl(c.purchases.previous)}
            delta={<Delta value={change(c.purchases.current, c.purchases.previous)} neutral />}
          />
        )}
      </div>

      {data.can_sales && data.drivers && <WhyView data={data} />}
      {data.can_sales && insights && <InsightsView insights={insights} />}
      {data.can_sales && pace && <PaceView pace={pace} />}
      {data.can_sales && calendar && <CalendarView calendar={calendar} />}
      {data.can_sales && weatherSales && <WeatherSalesView data={weatherSales} />}
      {data.can_sales && data.period.from !== data.period.to && <ExtremesCards current={data.extremes.current} previous={data.extremes.previous} />}

      <div className={styles.grid}>
        {data.can_sales && (
          <section className={styles.block}>
            <div className={styles.blockHead}>
              <h2>Vendas por dia</h2>
              <div className={styles.legend}>
                <span>Período</span>
                <span>Anterior</span>
              </div>
            </div>
            <LineChart label="Vendas por dia, período e anterior" points={daily.map((d) => ({ day: d.day, current: d.revenue, previous: d.previous_revenue }))} />
            {weather && <WeatherView weather={weather} days={daily.map((d) => d.day)} />}
          </section>
        )}
        {data.can_purchases && (
          <section className={styles.block}>
            <div className={styles.blockHead}>
              <h2>Compras por dia</h2>
              <p className={styles.hint}>Barra clara: o dia correspondente da comparação.</p>
            </div>
            <BarChart label="Compras por dia, período e anterior" points={daily.map((d) => ({ day: d.day, current: d.purchases, previous: d.previous_purchases }))} />
          </section>
        )}
        {data.can_sales && (
          <SellerTable rows={data.tables.sellers} active={params.vendedor} onPick={pick("vendedor")} sort={sort} onSort={changeSort} />
        )}
        {data.negative_margin && <NegativeMarginTable data={data.negative_margin} />}
        {data.single_sales && (
          <section className={`${styles.block} ${styles.wide}`}>
            <div className={styles.blockHead}>
              <h2>Vendas de 1 item{params.vendedor ? ` de ${labelOf("vendedor", params.vendedor)}` : ""}</h2>
              <p className={styles.hint}>As 100 mais recentes do período.</p>
            </div>
            {data.single_sales.length === 0 ? (
              <p className={styles.hint}>Nenhuma venda de 1 item no período.</p>
            ) : (
              <div className={styles.tableWrap}>
                <table className={styles.table}>
                  <thead>
                    <tr>
                      <th>Produto</th>
                      <th>Venda</th>
                      <th>Quando</th>
                      <th>Filial</th>
                      <th>Vendedor</th>
                      <th>Quantidade</th>
                      <th>Valor</th>
                    </tr>
                  </thead>
                  <tbody>
                    {data.single_sales.map((sale) => (
                      <tr key={`${sale.code}-${sale.sold_at}`}>
                        <td>{sale.product}</td>
                        <td>{sale.code}</td>
                        <td>{new Date(sale.sold_at).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" })}</td>
                        <td>{sale.branch}</td>
                        <td>{sale.seller ?? "—"}</td>
                        <td>{decimal(sale.quantity)}</td>
                        <td>{brl(sale.total)}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>
        )}
        {data.can_sales && (
          <section className={styles.block}>
            <div className={styles.blockHead}>
              <h2>Formas de pagamento</h2>
              <p className={styles.hint}>O traço marca o período anterior. Clique para filtrar.</p>
            </div>
            {data.tables.payments.length === 0 ? (
              <p className={styles.hint}>Nada no período.</p>
            ) : (
              <div className={styles.hbars}>
                {(() => {
                  const max = Math.max(1, ...data.tables.payments.map((p) => Math.max(p.current, p.previous)));
                  return data.tables.payments.map((payment) => (
                    <button
                      key={payment.key ?? payment.label}
                      type="button"
                      className={styles.hbar}
                      aria-pressed={params.pagamento === payment.key}
                      onClick={() => pick("pagamento")(params.pagamento === payment.key ? null : payment.key)}
                    >
                      <span>{PAYMENT_LABELS[payment.label] ?? payment.label}</span>
                      <span className={styles.hbarTrack}>
                        <span className={styles.hbarFill} style={{ width: `${(payment.current / max) * 100}%` }} />
                        <span className={styles.hbarMark} style={{ left: `${(payment.previous / max) * 100}%` }} />
                      </span>
                      <span>{brl(payment.current)}</span>
                    </button>
                  ));
                })()}
              </div>
            )}
          </section>
        )}
        {data.can_sales && (
          <RowTable title="Produtos mais vendidos" rows={data.tables.products} active={params.produto} onPick={pick("produto")} hint="Os 20 maiores do período." />
        )}
        {data.can_sales && <RowTable title="Categorias" rows={data.tables.categories} active={params.categoria} onPick={pick("categoria")} />}
        {data.can_sales && <RowTable title="Fabricantes" rows={data.tables.manufacturers} active={params.fabricante} onPick={pick("fabricante")} />}
        <RowTable
          title="Filiais"
          rows={data.tables.branches.map((row) => ({ ...row, current: data.can_sales ? row.current : (row.purchases ?? 0), previous: data.can_sales ? row.previous : (row.previous_purchases ?? 0) }))}
          active={params.filial}
          onPick={pick("filial")}
          hint={data.can_sales ? "Vendas de cada filial." : "Compras de cada filial."}
        />
        {data.can_purchases && <RowTable title="Fornecedores" rows={data.tables.suppliers} active={params.fornecedor} onPick={pick("fornecedor")} hint="Compras lançadas no período." />}
      </div>
    </div>
  );
}
