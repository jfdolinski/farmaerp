import styles from "./painel.module.css";
import { dayMonth, decimal, fullDate, integer, weatherText } from "./format";
import { Weather, WeatherDay } from "./types";

/**
 * Faixa de clima sob o gráfico de vendas por dia: barras de chuva (mm) e linha da temperatura máxima,
 * um ponto por dia do período, na mesma posição horizontal do gráfico de cima.
 */
function WeatherStrip({ days, byDay }: { days: string[]; byDay: Map<string, WeatherDay> }) {
  const width = 640;
  const height = 92;
  // Mesmas margens laterais do gráfico de vendas, para os dias ficarem alinhados.
  const pad = { top: 14, right: 12, bottom: 6, left: 56 };
  const inner = width - pad.left - pad.right;
  const x = (i: number) => pad.left + (days.length <= 1 ? inner / 2 : (i * inner) / (days.length - 1));
  const slot = days.length <= 1 ? 24 : Math.min(24, (inner / (days.length - 1)) * 0.7);
  const rows = days.map((day) => byDay.get(day) ?? null);
  const maxRain = Math.max(10, ...rows.map((r) => r?.rain_mm ?? 0));
  const temps = rows.map((r) => r?.temp_max ?? null).filter((t): t is number => t !== null);
  const low = temps.length > 0 ? Math.min(...temps) - 2 : 0;
  const high = temps.length > 0 ? Math.max(...temps) + 2 : 1;
  const base = height - pad.bottom;
  const tall = base - pad.top;
  const rainHeight = (mm: number) => Math.max(mm >= 0.1 ? 2 : 0, (tall * mm) / maxRain);
  const tempY = (t: number) => pad.top + tall * (1 - (t - low) / (high - low));
  // A linha quebra onde falta a medida do dia.
  const measured = (i: number) => rows[i]?.temp_max ?? null;
  const line = rows
    .map((_, i) => {
      const value = measured(i);
      if (value === null) return "";
      return `${i > 0 && measured(i - 1) !== null ? "L" : "M"}${x(i).toFixed(1)},${tempY(value).toFixed(1)}`;
    })
    .join(" ")
    .trim();
  return (
    <svg className={styles.chart} viewBox={`0 0 ${width} ${height}`} role="img" aria-label="Chuva e temperatura máxima por dia do período">
      <line className={styles.gridline} x1={pad.left} x2={width - pad.right} y1={base} y2={base} />
      <text className={styles.axis} x={pad.left - 6} y={pad.top + 4} textAnchor="end">
        {integer(Math.round(maxRain))} mm
      </text>
      <text className={styles.axis} x={pad.left - 6} y={base} textAnchor="end">
        0
      </text>
      {rows.map((r, i) =>
        r ? (
          <g key={days[i]}>
            {r.rain_mm !== null && r.rain_mm >= 0.1 && (
              <rect className={styles.rainBar} x={x(i) - slot / 2} y={base - rainHeight(r.rain_mm)} width={slot} height={rainHeight(r.rain_mm)} rx={1.5} />
            )}
            {/* Área inteira do dia, para a dica aparecer em qualquer altura. */}
            <rect x={x(i) - slot / 2} y={0} width={slot} height={height} fill="transparent">
              <title>{`${fullDate(days[i])}: ${weatherText(r)}`}</title>
            </rect>
          </g>
        ) : null,
      )}
      {line && <path className={styles.tempLine} d={line} />}
      {days.length <= 40 &&
        rows.map((r, i) =>
          r && r.temp_max !== null ? (
            <circle key={days[i]} className={styles.tempDot} cx={x(i)} cy={tempY(r.temp_max)} r={2}>
              <title>{`${fullDate(days[i])}: ${weatherText(r)}`}</title>
            </circle>
          ) : null,
        )}
    </svg>
  );
}

/** Clima do período sob as vendas por dia, com a origem do dado e as filiais sem clima. */
export function WeatherView({ weather, days }: { weather: Weather; days: string[] }) {
  if (weather.sources.length === 0 && weather.missing.length === 0) return null;
  const byDay = new Map(weather.days.map((d) => [d.day, d]));
  const shown = days.filter((day) => byDay.has(day));
  const rainy = shown.filter((day) => (byDay.get(day)?.rain_mm ?? 0) >= 1).length;
  const source =
    weather.sources.length === 1
      ? `estação ${weather.sources[0].station}${weather.sources[0].state ? ` (${weather.sources[0].state})` : ""}, a ${decimal(weather.sources[0].distance_km)} km da filial`
      : `média de ${integer(weather.sources.length)} filiais, cada uma pela estação mais próxima`;
  const noLocation = weather.missing.filter((m) => m.reason === "location").map((m) => m.branch);
  const noStation = weather.missing.filter((m) => m.reason === "station").map((m) => m.branch);
  return (
    <div className={styles.weather}>
      {weather.sources.length > 0 && (
        <>
          <div className={styles.blockHead}>
            <h3 className={styles.weatherTitle}>Clima</h3>
            <div className={styles.weatherLegend}>
              <span>Chuva (mm)</span>
              <span>Temperatura máxima</span>
            </div>
          </div>
          {shown.length > 0 ? (
            <>
              <WeatherStrip days={days} byDay={byDay} />
              <p className={styles.hint}>
                {rainy === 0 ? "Nenhum dia de chuva" : rainy === 1 ? "1 dia de chuva" : `${integer(rainy)} dias de chuva`} em {integer(shown.length)}{" "}
                {shown.length === 1 ? "dia com medida" : "dias com medida"}
                {shown.length < days.length ? ` (de ${dayMonth(shown[0])} a ${dayMonth(shown[shown.length - 1])})` : ""}. Dados do INMET: {source}.
              </p>
            </>
          ) : (
            <p className={styles.hint}>
              Sem clima neste período. O INMET fornece os últimos 90 dias; daqui em diante o histórico é guardado todo dia, de madrugada.
            </p>
          )}
        </>
      )}
      {noLocation.length > 0 && (
        <p className={styles.hint}>
          Sem clima por falta da localização no cadastro da filial: {noLocation.join(", ")}.
        </p>
      )}
      {noStation.length > 0 && <p className={styles.hint}>Sem estação do INMET a até 150 km: {noStation.join(", ")}.</p>}
    </div>
  );
}
