import styles from "./painel.module.css";
import { brl, compactBrl, integer, percent } from "./format";
import { Pace } from "./types";

const GOAL_STATUS = { above: "deve bater a meta", near: "no limite da meta", below: "abaixo da meta" } as const;

/** Curva acumulada de hoje sobre a faixa (menor e maior) e a mediana dos dias iguais. */
function PaceChart({ pace }: { pace: Pace }) {
  const width = 640;
  const height = 200;
  const pad = { top: 12, right: 12, bottom: 24, left: 56 };
  // Só as horas com movimento (da primeira venda à última, de hoje ou dos dias iguais).
  const top = pace.hours[23]?.high ?? 0;
  const first = Math.max(0, pace.hours.findIndex((h) => (h.high ?? 0) > 0 || (h.today ?? 0) > 0));
  const lastBand = pace.hours.findIndex((h) => (h.high ?? 0) >= top);
  const lastToday = pace.hours.reduce((last, h) => (h.today !== null ? h.hour : last), 0);
  const last = Math.min(23, Math.max(first + 1, lastBand, lastToday));
  const hours = pace.hours.slice(first, last + 1);
  const max = Math.max(1, ...hours.map((h) => Math.max(h.high ?? 0, h.today ?? 0)));
  const x = (i: number) => pad.left + (i * (width - pad.left - pad.right)) / Math.max(1, hours.length - 1);
  const y = (v: number) => pad.top + (height - pad.top - pad.bottom) * (1 - v / max);
  const path = (values: number[]) => values.map((v, i) => `${i === 0 ? "M" : "L"}${x(i).toFixed(1)},${y(v).toFixed(1)}`).join(" ");
  const band = `${path(hours.map((h) => h.high ?? 0))} ${hours
    .map((h, i) => `L${x(hours.length - 1 - i).toFixed(1)},${y(hours[hours.length - 1 - i].low ?? 0).toFixed(1)}`)
    .join(" ")} Z`;
  const todayPoints = hours.filter((h) => h.today !== null);
  const labels = [...new Set([0, Math.floor((hours.length - 1) / 2), hours.length - 1])];
  return (
    <svg className={styles.chart} viewBox={`0 0 ${width} ${height}`} role="img" aria-label="Vendas acumuladas de hoje, hora a hora, sobre a faixa dos dias iguais">
      {[0, 0.5, 1].map((f) => (
        <g key={f}>
          <line className={styles.gridline} x1={pad.left} x2={width - pad.right} y1={y(max * f)} y2={y(max * f)} />
          <text className={styles.axis} x={pad.left - 6} y={y(max * f) + 4} textAnchor="end">
            {compactBrl(max * f)}
          </text>
        </g>
      ))}
      {pace.samples > 0 && <path className={styles.band} d={band} />}
      {pace.samples > 0 && <path className={styles.previous} d={path(hours.map((h) => h.median ?? 0))} />}
      <path className={styles.current} d={path(todayPoints.map((h) => h.today ?? 0))} />
      {todayPoints.map((h, i) => (
        <circle key={h.hour} cx={x(i)} cy={y(h.today ?? 0)} r={2.5} fill="var(--brand)">
          <title>{`Até as ${h.hour + 1}h: ${brl(h.today)} (normal: ${brl(h.median)}; de ${brl(h.low)} a ${brl(h.high)})`}</title>
        </circle>
      ))}
      {labels.map((i) => (
        <text key={i} className={styles.axis} x={x(i)} y={height - 6} textAnchor="middle">
          {hours[i] ? `${hours[i].hour + 1}h` : ""}
        </text>
      ))}
    </svg>
  );
}

/** Ritmo do dia e projeção de fechamento do dia e do mês. */
export function PaceView({ pace }: { pace: Pace }) {
  const ahead = pace.ahead ?? 0;
  const month = pace.month;
  return (
    <section className={styles.block}>
      <div className={styles.blockHead}>
        <h2>Ritmo de hoje</h2>
        <p className={styles.hint}>
          {pace.samples > 0
            ? `Comparado com ${integer(pace.samples)} ${pace.samples === 1 ? "dia igual" : "dias iguais"} (mesmo dia da semana, últimas 8 semanas), até as ${pace.now}.`
            : "Ainda não há dias iguais (mesmo dia da semana nas últimas 8 semanas) para comparar o ritmo."}
        </p>
      </div>
      <div className={styles.cards}>
        <div className={styles.card}>
          <span className={styles.cardLabel}>Hoje até as {pace.now}</span>
          <span className={styles.cardValue}>{brl(pace.so_far)}</span>
          {pace.expected !== null && (pace.expected > 0 || pace.so_far > 0) && (
            <span className={styles.cardFoot}>
              <span className={styles.delta} data-tone={ahead > 0 ? "good" : ahead < 0 ? "bad" : "flat"}>
                {ahead > 0 ? "▲" : ahead < 0 ? "▼" : "■"} {brl(Math.abs(ahead))} {ahead < 0 ? "atrás" : "à frente"}
              </span>
              <span>normal para a hora: {brl(pace.expected)}</span>
            </span>
          )}
        </div>
        {pace.day && (
          <div className={styles.card}>
            <span className={styles.cardLabel}>O dia deve fechar em</span>
            <span className={styles.cardValue}>{brl(pace.day.projection)}</span>
            <span className={styles.hint}>
              entre {brl(pace.day.low)} e {brl(pace.day.high)}
            </span>
            <span className={styles.cardFoot}>
              <span>dia típico: {brl(pace.typical_day)}</span>
            </span>
          </div>
        )}
        <div className={styles.card}>
          <span className={styles.cardLabel}>O mês deve fechar em</span>
          <span className={styles.cardValue}>{brl(month.projection)}</span>
          <span className={styles.hint}>
            entre {brl(month.low)} e {brl(month.high)}; até agora {brl(month.so_far)}
          </span>
          <span className={styles.cardFoot}>
            {month.goal !== null && month.goal_status ? (
              <>
                <span className={styles.delta} data-tone={month.goal_status === "above" ? "good" : month.goal_status === "below" ? "bad" : "flat"}>
                  {GOAL_STATUS[month.goal_status]}
                </span>
                <span>
                  {percent(month.goal_pct)} de {brl(month.goal)}
                </span>
              </>
            ) : (
              <span>sem meta lançada para o mês</span>
            )}
          </span>
        </div>
      </div>
      <div className={styles.legend}>
        <span>Hoje</span>
        <span>Normal (mediana); faixa: do menor ao maior dia igual</span>
      </div>
      <div className={styles.paceChart}>
        <PaceChart pace={pace} />
      </div>
    </section>
  );
}
