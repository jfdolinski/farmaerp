import styles from "./painel.module.css";
import { brl, dayMonth, decimal, fullDate, integer } from "./format";
import { Dashboard, Insights, Row, Signal } from "./types";

const SIGNAL_TEXT = { good: "no normal ou acima", warn: "atenção", bad: "abaixo do normal" } as const;
const SIGNAL_TONE = { good: "good", warn: "warn", bad: "bad" } as const;

/** Cartão com o realizado, o normal e o sinal. */
function SignalCard({ label, signal, format }: { label: string; signal: Signal; format: (value: number | null) => string }) {
  const pct = signal.current !== null && signal.expected ? ((signal.current - signal.expected) / signal.expected) * 100 : null;
  return (
    <div className={styles.card}>
      <span className={styles.cardLabel}>{label}</span>
      <span className={styles.cardValue}>{format(signal.current)}</span>
      <span className={styles.cardFoot}>
        {signal.status ? (
          <span className={styles.signal} data-tone={SIGNAL_TONE[signal.status]}>
            {SIGNAL_TEXT[signal.status]}
            {pct === null ? "" : ` (${pct > 0 ? "+" : ""}${decimal(Math.round(pct * 10) / 10)}%)`}
          </span>
        ) : (
          <span className={styles.delta} data-tone="flat">
            sem normal
          </span>
        )}
        <span>normal: {format(signal.expected)}</span>
      </span>
    </div>
  );
}

/** Quanto do recorde já foi feito. */
const share = (value: number, record: number | undefined) => (record ? `${decimal(Math.round((value / record) * 1000) / 10)}% do recorde` : "");

/** Normal esperado do período e recordes das filiais vistas. */
export function InsightsView({ insights }: { insights: Insights }) {
  const { normal, records } = insights;
  const off = normal.daily.filter((d) => d.status === "bad" || d.status === "warn");
  return (
    <>
      <section className={styles.block}>
        <div className={styles.blockHead}>
          <h2>Normal esperado</h2>
          <p className={styles.hint}>
            {normal.days > 0
              ? `Cada dia contra a mediana do mesmo dia da semana nas 8 semanas anteriores (${integer(normal.days)} ${normal.days === 1 ? "dia" : "dias"} com normal; hoje, até as ${insights.now}).`
              : "Ainda não há histórico do mesmo dia da semana nas 8 semanas anteriores."}
          </p>
        </div>
        {normal.days > 0 && (
          <>
            <div className={styles.cards}>
              <SignalCard label="Faturamento" signal={normal.revenue} format={brl} />
              <SignalCard label="Vendas" signal={normal.sales} format={(v) => (v === null ? "—" : Number.isInteger(v) ? integer(v) : decimal(v))} />
              <SignalCard label="Ticket médio" signal={normal.avg_ticket} format={brl} />
            </div>
            {normal.daily.length > 1 && (
              <div className={styles.signalDays} role="img" aria-label="Sinal de cada dia do período contra o normal">
                {normal.daily.map((d) => (
                  <span
                    key={d.day}
                    className={styles.signalDay}
                    data-tone={d.status ?? "none"}
                    title={`${fullDate(d.day)}: ${brl(d.revenue)} (normal: ${brl(d.expected)})`}
                  />
                ))}
              </div>
            )}
            {off.length > 0 && normal.daily.length > 1 && (
              <p className={styles.hint}>
                Dias fora do normal:{" "}
                {off
                  .slice(-6)
                  .map((d) => `${dayMonth(d.day)} ${brl(d.revenue)} (normal ${brl(d.expected)})`)
                  .join(", ")}
                {off.length > 6 ? ` e mais ${off.length - 6}` : ""}.
              </p>
            )}
          </>
        )}
      </section>
      {records.day && (
        <section className={styles.block}>
          <div className={styles.blockHead}>
            <h2>Recordes</h2>
            <p className={styles.hint}>De todo o histórico das filiais vistas.</p>
          </div>
          <div className={styles.cards}>
            <div className={styles.card}>
              <span className={styles.cardLabel}>Melhor dia</span>
              <span className={styles.cardValue}>{brl(records.day.revenue)}</span>
              <span className={styles.hint}>{fullDate(records.day.day)}</span>
              <span className={styles.cardFoot}>
                <span>
                  hoje: {brl(records.today)}, {share(records.today, records.day.revenue)}
                </span>
              </span>
            </div>
            {records.week && (
              <div className={styles.card}>
                <span className={styles.cardLabel}>Melhor semana</span>
                <span className={styles.cardValue}>{brl(records.week.revenue)}</span>
                <span className={styles.hint}>semana de {fullDate(records.week.week)}</span>
                <span className={styles.cardFoot}>
                  <span>
                    esta semana: {brl(records.this_week)}, {share(records.this_week, records.week.revenue)}
                  </span>
                </span>
              </div>
            )}
            {records.hour && (
              <div className={styles.card}>
                <span className={styles.cardLabel}>Melhor hora</span>
                <span className={styles.cardValue}>{brl(records.hour.revenue)}</span>
                <span className={styles.hint}>
                  {fullDate(records.hour.day)}, das {records.hour.hour}h às {records.hour.hour + 1}h
                </span>
              </div>
            )}
          </div>
        </section>
      )}
    </>
  );
}

const DRIVERS = [
  ["sales", "Número de vendas"],
  ["items", "Itens por venda"],
  ["price", "Preço médio do item"],
  ["discount", "Desconto"],
] as const;

/** Quem mais puxou a diferença para cima e para baixo numa das tabelas do painel. */
function movers(rows: Row[]): { up: Row[]; down: Row[] } {
  const sorted = rows.map((row) => ({ ...row, delta: row.current - row.previous })).sort((x, y) => y.delta - x.delta);
  return { up: sorted.filter((r) => r.delta > 0).slice(0, 3), down: sorted.filter((r) => r.delta < 0).slice(-3).reverse() };
}

/** Por que mudou: a diferença de faturamento repartida, e quem mais puxou por filial, vendedor e categoria. */
export function WhyView({ data }: { data: Dashboard }) {
  const drivers = data.drivers;
  if (!drivers) return null;
  const max = Math.max(1, ...DRIVERS.map(([key]) => Math.abs(drivers[key])));
  const signed = (value: number) => `${value > 0 ? "+" : value < 0 ? "−" : ""}${brl(Math.abs(value))}`;
  const groups: [string, Row[]][] = [
    ["Filial", data.tables.branches],
    ["Vendedor", data.tables.sellers],
    ["Categoria", data.tables.categories],
  ];
  return (
    <section className={styles.block}>
      <div className={styles.blockHead}>
        <h2>Por que mudou</h2>
        <p className={styles.hint}>
          O faturamento {drivers.change >= 0 ? "subiu" : "caiu"} {brl(Math.abs(drivers.change))} sobre a comparação. Quanto veio de cada parte:
        </p>
      </div>
      <div className={styles.drivers}>
        {DRIVERS.map(([key, label]) => (
          <div key={key} className={styles.driver}>
            <span>{label}</span>
            <span className={styles.driverTrack}>
              <span
                className={styles.driverBar}
                data-tone={drivers[key] >= 0 ? "good" : "bad"}
                style={{ width: `${(Math.abs(drivers[key]) / max) * 50}%`, [drivers[key] >= 0 ? "left" : "right"]: "50%" }}
              />
            </span>
            <span className={styles.delta} data-tone={drivers[key] > 0 ? "good" : drivers[key] < 0 ? "bad" : "flat"}>
              {signed(drivers[key])}
            </span>
          </div>
        ))}
      </div>
      <div className={styles.moverGroups}>
        {groups.map(([name, rows]) => {
          const { up, down } = movers(rows);
          if (up.length + down.length === 0 || rows.length < 2) return null;
          return (
            <div key={name}>
              <span className={styles.cardLabel}>{name}</span>
              <ul className={styles.moverList}>
                {[...up, ...down].map((row) => (
                  <li key={row.key ?? row.label}>
                    <span>{row.label}</span>
                    <span className={styles.delta} data-tone={row.current - row.previous > 0 ? "good" : "bad"}>
                      {signed(row.current - row.previous)}
                    </span>
                  </li>
                ))}
              </ul>
            </div>
          );
        })}
      </div>
    </section>
  );
}
