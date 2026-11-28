"use client";

import { useRouter } from "next/navigation";
import { useEffect, useState, useTransition } from "react";
import styles from "./painel.module.css";
import { Card, Delta, RowTable } from "./dashboard-view";
import { ago, brl, change, decimal, fullDate, integer, presets } from "./format";
import { StockDashboard, StockProductRow } from "./types";

type Params = Record<string, string>;

/** Filtros que valem no estoque (vendedor, fornecedor e pagamento não se aplicam). */
const STOCK_FILTERS = [
  ["filial", "Filial"],
  ["categoria", "Categoria"],
  ["fabricante", "Fabricante"],
  ["produto", "Produto"],
] as const;
type StockFilter = (typeof STOCK_FILTERS)[number][0];

const BAND_TEXT: Record<number, string> = { 30: "30 a 59 dias", 60: "60 a 89 dias", 90: "90 a 179 dias", 180: "180 dias ou mais" };

const dayText = (iso: string | null | undefined) => (iso ? fullDate(iso) : "nunca vendeu");

/** Tabela de produtos: clicar no produto filtra a aba por ele. */
function ProductTable({
  title,
  hint,
  rows,
  columns,
  active,
  onPick,
  empty,
}: {
  title: string;
  hint?: string;
  rows: StockProductRow[];
  columns: { label: string; value: (row: StockProductRow) => React.ReactNode }[];
  active: string | undefined;
  onPick: (key: string | null) => void;
  empty: string;
}) {
  return (
    <section className={styles.block}>
      <div className={styles.blockHead}>
        <h2>{title}</h2>
        {hint && <p className={styles.hint}>{hint}</p>}
      </div>
      {rows.length === 0 ? (
        <p className={styles.hint}>{empty}</p>
      ) : (
        <div className={styles.tableWrap}>
          <table className={styles.table}>
            <thead>
              <tr>
                <th>Produto</th>
                {columns.map((column) => (
                  <th key={column.label}>{column.label}</th>
                ))}
              </tr>
            </thead>
            <tbody>
              {rows.map((row, index) => (
                <tr
                  key={`${row.product_id}-${row.branch_id}-${row.batch_number ?? ""}-${index}`}
                  className={`${styles.clickable} ${row.product_id === active ? styles.selected : ""}`}
                  onClick={() => onPick(row.product_id === active ? null : row.product_id)}
                  title={row.product_id === active ? "Tirar o filtro" : "Filtrar o estoque por este produto"}
                >
                  <td>
                    {row.product_name}
                    <span className={styles.sub}>{row.branch_name}</span>
                  </td>
                  {columns.map((column) => (
                    <td key={column.label}>{column.value(row)}</td>
                  ))}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}

export function StockView({ data, params, today }: { data: StockDashboard; params: Params; today: string }) {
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
    query.set("aba", "estoque");
    for (const [key, value] of Object.entries(changes)) {
      if (value === null || value === "") query.delete(key);
      else query.set(key, value);
    }
    startTransition(() => router.replace(`/?${query.toString()}`, { scroll: false }));
  };
  const pick = (param: StockFilter) => (key: string | null) => navigate({ [param]: key });

  const t = data.tables;
  const labelOf = (param: StockFilter, key: string): string => {
    if (param === "produto") {
      return [...t.rupture, ...t.stopped, ...t.expiring].find((row) => row.product_id === key)?.product_name ?? "selecionado";
    }
    const list = param === "filial" ? t.branches : param === "categoria" ? t.categories : t.manufacturers;
    return list.find((row) => row.key === key)?.label ?? "selecionado";
  };
  const active = STOCK_FILTERS.filter(([param]) => params[param]);
  const c = data.cards;
  const valueLabel = data.can_cost ? "a custo" : "a preço de venda";
  const isNow = data.period.stock_day === today;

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
          Estoque {isNow ? "de agora" : `do fim de ${fullDate(data.period.stock_day)}`}, comparado com o fim de {fullDate(data.previous.to)}.
          Vendas de {fullDate(data.period.from)} a {fullDate(data.period.to)} para a cobertura e o giro.
          <br />
          Dados atualizados {now === null ? "" : ago(data.refreshed_at, now)} (a cada 15 minutos)
        </div>
      </div>

      {active.length > 0 && (
        <div className={styles.chips}>
          {active.map(([param, name]) => (
            <span key={param} className={styles.chip}>
              {name}: {labelOf(param, params[param])}
              <button type="button" aria-label={`Tirar o filtro de ${name.toLowerCase()}`} onClick={() => navigate({ [param]: null })}>
                ×
              </button>
            </span>
          ))}
          <button type="button" className={styles.preset} onClick={() => navigate(Object.fromEntries(STOCK_FILTERS.map(([p]) => [p, null])))}>
            Limpar filtros
          </button>
        </div>
      )}

      <div className={styles.cards}>
        {c.cost_value && (
          <Card
            label="Estoque a custo"
            value={brl(c.cost_value.current)}
            previous={brl(c.cost_value.previous)}
            delta={<Delta value={change(c.cost_value.current, c.cost_value.previous)} neutral />}
          />
        )}
        <Card
          label="Estoque a preço de venda"
          value={brl(c.price_value.current)}
          previous={brl(c.price_value.previous)}
          delta={<Delta value={change(c.price_value.current, c.price_value.previous)} neutral />}
        />
        <Card
          label="Produtos com saldo"
          value={integer(c.products_with_stock.current)}
          previous={integer(c.products_with_stock.previous)}
          delta={<Delta value={change(c.products_with_stock.current, c.products_with_stock.previous)} neutral />}
        />
        <Card
          label="Cobertura"
          value={c.coverage_days.current === null ? "—" : `${decimal(c.coverage_days.current)} dias`}
          extra="Quanto o estoque dura no ritmo de venda do período"
          previous={c.coverage_days.previous === null ? "—" : `${decimal(c.coverage_days.previous)} dias`}
          delta={<Delta value={change(c.coverage_days.current, c.coverage_days.previous)} lowerIsBetter />}
        />
        {c.turnover && (
          <Card
            label="Giro"
            value={c.turnover.current === null ? "—" : `${decimal(c.turnover.current)}×`}
            extra="Custo vendido no período ÷ estoque a custo"
            previous={c.turnover.previous === null ? "—" : `${decimal(c.turnover.previous)}×`}
            delta={<Delta value={change(c.turnover.current, c.turnover.previous)} />}
          />
        )}
        <Card
          label="Ruptura"
          focus
          value={integer(c.rupture.current)}
          extra="Sem saldo e com venda nos últimos 30 dias"
          previous={integer(c.rupture.previous)}
          delta={<Delta value={change(c.rupture.current, c.rupture.previous)} lowerIsBetter />}
        />
        <Card
          label="Parados"
          value={integer(c.stopped.current)}
          extra={`Com saldo e 90 dias ou mais sem venda${c.stopped.current_value === null ? "" : ` · ${brl(c.stopped.current_value)} a custo`}`}
          previous={integer(c.stopped.previous)}
          delta={<Delta value={change(c.stopped.current, c.stopped.previous)} lowerIsBetter />}
        />
        <Card
          label="Lotes vencendo"
          value={integer(c.expiring.d30)}
          extra={`em até 30 dias · ${integer(c.expiring.d60)} em 31 a 60 · ${integer(c.expiring.d90)} em 61 a 90${c.expiring.expired > 0 ? ` · ${integer(c.expiring.expired)} vencidos` : ""}${c.expiring.value === null ? "" : ` · ${brl(c.expiring.value)} a custo`}`}
          previous="—"
          delta={<span className={styles.delta} data-tone="flat">agora</span>}
        />
      </div>

      <div className={styles.grid}>
        <ProductTable
          title="Ruptura"
          hint="Sem saldo e vendendo: os que mais venderam nos últimos 30 dias primeiro."
          rows={t.rupture}
          active={params.produto}
          onPick={pick("produto")}
          empty="Nenhum produto em ruptura."
          columns={[
            { label: "Vendido em 30 dias", value: (row) => decimal(row.sold_30d) },
            { label: "Saldo", value: (row) => decimal(row.quantity) },
            { label: "Última venda", value: (row) => dayText(row.last_sale_day) },
          ]}
        />
        <ProductTable
          title="Sem venda há 30 dias ou mais"
          hint={`${integer(t.stopped_bands.d30)} de 30 a 59 dias · ${integer(t.stopped_bands.d60)} de 60 a 89 · ${integer(t.stopped_bands.d90)} de 90 a 179 · ${integer(t.stopped_bands.d180)} com 180 ou mais. Os de maior valor primeiro.`}
          rows={t.stopped}
          active={params.produto}
          onPick={pick("produto")}
          empty="Nenhum produto com saldo sem venda há 30 dias."
          columns={[
            { label: "Saldo", value: (row) => decimal(row.quantity) },
            { label: data.can_cost ? "Valor a custo" : "Valor a preço", value: (row) => brl(data.can_cost ? row.cost_value : row.price_value) },
            { label: "Última venda", value: (row) => dayText(row.last_sale_day) },
            { label: "Faixa", value: (row) => (row.band ? BAND_TEXT[row.band] : "—") },
          ]}
        />
        <ProductTable
          title="Lotes vencendo"
          hint="Vencidos e com validade nos próximos 90 dias, dos que vencem antes."
          rows={t.expiring}
          active={params.produto}
          onPick={pick("produto")}
          empty="Nenhum lote vencendo nos próximos 90 dias."
          columns={[
            { label: "Lote", value: (row) => row.batch_number },
            { label: "Validade", value: (row) => (row.expires_on ? fullDate(row.expires_on) : "—") },
            {
              label: "Faltam",
              value: (row) => (row.days_left === undefined ? "—" : row.days_left < 0 ? `vencido há ${-row.days_left} dias` : `${row.days_left} dias`),
            },
            { label: "Saldo", value: (row) => decimal(row.quantity) },
            ...(data.can_cost ? [{ label: "Valor a custo", value: (row: StockProductRow) => brl(row.cost_value) }] : []),
          ]}
        />
        <RowTable title={`Estoque por filial (${valueLabel})`} rows={t.branches} active={params.filial} onPick={pick("filial")} />
        <RowTable title={`Estoque por categoria (${valueLabel})`} rows={t.categories} active={params.categoria} onPick={pick("categoria")} />
        <RowTable title={`Estoque por fabricante (${valueLabel})`} rows={t.manufacturers} active={params.fabricante} onPick={pick("fabricante")} />
      </div>
    </div>
  );
}
