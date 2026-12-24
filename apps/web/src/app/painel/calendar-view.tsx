import styles from "./painel.module.css";
import { brl, dayMonth, decimal, fullDate, integer } from "./format";
import { Calendar, SalesAlerts } from "./types";

const STATUS_TEXT = { strong: "forte", weak: "fraco", normal: "comum" } as const;
const STATUS_TONE = { strong: "good", weak: "bad", normal: "flat" } as const;

/** "+35%" ou "-20%" sobre um dia comum. */
const over = (index: number) => {
  const pct = Math.round((index - 1) * 100);
  return `${pct > 0 ? "+" : ""}${integer(pct)}%`;
};

/** Filiais vendendo abaixo do normal para o horário, hoje (as mesmas do aviso no celular). */
export function AlertsView({ alerts, branch }: { alerts: SalesAlerts; branch?: string }) {
  const today = alerts.alerts.filter((a) => a.day === alerts.today && (!branch || a.branch_id === branch));
  if (today.length === 0) return null;
  return (
    <section className={styles.alertBox} role="status">
      <strong>Vendas abaixo do normal para o horário</strong>
      <ul>
        {today.map((a) => (
          <li key={a.id}>
            {a.branch}: {brl(a.so_far)} até as {a.hour}h, contra {brl(a.expected)} de um dia igual ({decimal(a.pct)}%).
            {a.rain_mm !== null && a.rain_mm !== undefined && a.rain_mm >= 1 ? ` Choveu ${decimal(a.rain_mm)} mm no dia.` : ""}
          </li>
        ))}
      </ul>
    </section>
  );
}

/** Calendário da farmácia: os dias do mês e os dias úteis que costumam vender mais ou menos. */
export function CalendarView({ calendar }: { calendar: Calendar }) {
  const known = calendar.days.filter((d) => d.status !== null);
  const strong = calendar.days.filter((d) => d.status === "strong");
  const weak = calendar.days.filter((d) => d.status === "weak");
  const business = calendar.business_days.filter((d) => d.status === "strong" || d.status === "weak");
  return (
    <section className={styles.block}>
      <div className={styles.blockHead}>
        <h2>Calendário da farmácia</h2>
        <p className={styles.hint}>
          {known.length > 0
            ? `Dias do mês que fogem do comum, pelas vendas de ${dayMonth(calendar.from)} a ${fullDate(calendar.to)}, já sem o efeito do dia da semana.`
            : "Ainda não há histórico bastante: são precisos pelo menos 3 meses de vendas."}
        </p>
      </div>
      {known.length > 0 && (
        <>
          <div className={styles.calendarDays} role="img" aria-label="Dias do mês: fortes, fracos e comuns">
            {calendar.days.map((d) => (
              <span
                key={d.day}
                className={styles.calendarDay}
                data-tone={d.status ? STATUS_TONE[d.status] : "none"}
                title={
                  d.status && d.index !== null
                    ? `Dia ${d.day}: ${STATUS_TEXT[d.status]} (${over(d.index)} sobre um dia comum, em ${integer(d.samples)} meses)`
                    : `Dia ${d.day}: sem histórico bastante`
                }
              >
                {d.day}
              </span>
            ))}
          </div>
          <p className={styles.hint}>
            {strong.length > 0
              ? `Dias fortes: ${strong.map((d) => `${d.day} (${over(d.index ?? 1)})`).join(", ")}.`
              : "Nenhum dia do mês vende bem acima do comum."}
            {weak.length > 0 ? ` Dias fracos: ${weak.map((d) => `${d.day} (${over(d.index ?? 1)})`).join(", ")}.` : ""}
            {known.length < calendar.days.length ? " Os dias apagados ainda não têm 3 meses de histórico." : ""}
          </p>
          {business.length > 0 && (
            <p className={styles.hint}>
              Por dia útil do mês: {business.map((d) => `${d.number}º ${STATUS_TEXT[d.status ?? "normal"]} (${over(d.index)})`).join(", ")}.
            </p>
          )}
          {calendar.next_strong && (
            <p className={styles.hint}>
              Próximo dia forte: <strong>{fullDate(calendar.next_strong.date)}</strong> (costuma vender {over(calendar.next_strong.index)}). Vale
              reforçar a escala e o estoque.
            </p>
          )}
        </>
      )}
    </section>
  );
}
