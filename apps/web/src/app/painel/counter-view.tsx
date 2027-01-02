"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useEffect, useState, useTransition } from "react";
import styles from "./painel.module.css";
import { brl, dayMonth, fullDate, integer, percent, presets, share, waitText, workedText } from "./format";
import type { CounterDashboard, CounterNumbers } from "./types";

type Params = Record<string, string>;

const REASONS = { free: "▲ Havia atendente livre", busy: "◐ Atendentes ocupados", none: "○ Sem atendente no balcão" } as const;
const STATES = { counting: "● Contando", idle: "◐ Ligado, sem contar", offline: "○ Offline" } as const;
const STATION = { desk: "Balcão", door: "Porta" } as const;
const clock = (iso: string) => new Date(iso).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

function Figure({ label, value, detail, focus }: { label: string; value: string; detail: string; focus?: boolean }) {
  return (
    <div className={styles.card} data-focus={focus ? "true" : undefined}>
      <span className={styles.cardLabel}>{label}</span>
      <span className={styles.cardValue}>{value}</span>
      <span className={styles.cardFoot}>{detail}</span>
    </div>
  );
}

/** O mesmo cruzamento por hora, por dia e por filial. */
function CrossTable<T extends CounterNumbers>({
  title,
  hint,
  first,
  rows,
  name,
  onPick,
}: {
  title: string;
  hint: string;
  first: string;
  rows: T[];
  name: (row: T) => string;
  onPick?: (row: T) => void;
}) {
  const desk = rows.filter((row) => row.seconds > 0 || row.arrived > 0);
  const max = Math.max(1, ...desk.map((row) => row.arrived));
  return (
    <section className={`${styles.block} ${styles.wide}`}>
      <div className={styles.blockHead}>
        <h2>{title}</h2>
        <p className={styles.hint}>{hint}</p>
      </div>
      {desk.length === 0 ? (
        <p className={styles.hint}>Nenhum celular contou no balcão neste período.</p>
      ) : (
        <div className={styles.tableWrap}>
          <table className={styles.table}>
            <thead>
              <tr>
                <th>{first}</th>
                <th>Chegaram</th>
                <th>Atendidos</th>
                <th>Sem atendimento</th>
                <th>Não sei</th>
                <th>Espera média</th>
                <th>Vendas</th>
                <th>Tempo contando</th>
              </tr>
            </thead>
            <tbody>
              {desk.map((row) => (
                <tr
                  key={name(row)}
                  className={onPick ? styles.clickable : undefined}
                  onClick={onPick ? () => onPick(row) : undefined}
                  title={onPick ? "Filtrar por esta filial" : undefined}
                >
                  <td>{name(row)}</td>
                  <td>
                    {integer(row.arrived)}
                    <span className={styles.goalBar} aria-hidden="true">
                      <span className={styles.goalFill} style={{ width: `${(100 * row.arrived) / max}%` }} />
                    </span>
                  </td>
                  <td>
                    {integer(row.attended)}
                    <span className={styles.sub}>{percent(share(row.attended, row.arrived))}</span>
                  </td>
                  <td>
                    {integer(row.walked_out)}
                    <span className={styles.sub}>{percent(share(row.walked_out, row.arrived))}</span>
                  </td>
                  <td>{integer(row.unknown)}</td>
                  <td>{waitText(row.wait_avg)}</td>
                  <td>{integer(row.sales)}</td>
                  <td>{workedText(row.seconds)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}

/** Movimento da loja: quem o Suri Contador detectou, quem foi atendido e as vendas do mesmo tempo. */
export function CounterView({ data, params, today }: { data: CounterDashboard; params: Params; today: string }) {
  const router = useRouter();
  const [pending, startTransition] = useTransition();
  const [from, setFrom] = useState(data.period.from);
  const [to, setTo] = useState(data.period.to);
  const live = data.period.to === today;
  // Com o dia de hoje na tela, os números chegam sozinhos.
  useEffect(() => {
    if (!live) return;
    const timer = setInterval(() => {
      if (document.visibilityState === "visible") router.refresh();
    }, 60_000);
    return () => clearInterval(timer);
  }, [live, router]);
  const navigate = (changes: Record<string, string | null>) => {
    const query = new URLSearchParams(params);
    query.set("aba", "movimento");
    for (const [key, value] of Object.entries(changes)) {
      if (value === null || value === "") query.delete(key);
      else query.set(key, value);
    }
    startTransition(() => router.replace(`/?${query.toString()}`, { scroll: false }));
  };
  const t = data.total;
  const door = t.door_seconds > 0 || t.entered > 0 || t.left > 0;
  const branchName = data.branches.find((row) => row.branch_id === params.filial)?.name ?? "selecionada";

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
              onClick={() => {
                setFrom(preset.from);
                setTo(preset.to);
                navigate({ de: preset.from, ate: preset.to });
              }}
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
        {params.filial && (
          <div className={styles.chips}>
            <span className={styles.chip}>
              Filial: {branchName}
              <button type="button" aria-label="Tirar o filtro de filial" onClick={() => navigate({ filial: null })}>
                ×
              </button>
            </span>
          </div>
        )}
      </div>

      {data.devices.length === 0 && (
        <section className={styles.block}>
          <h2>Nenhum celular ligado</h2>
          <p className={styles.hint}>
            Gere o código em <Link href="/terminais">Terminais › Situação › Suri Contador</Link> e, no celular, toque em Ligar ao Suri web.
          </p>
        </section>
      )}

      <div className={styles.cards}>
        <Figure label="Chegaram ao balcão" value={integer(t.arrived)} detail="clientes detectados" />
        <Figure label="Atendidos" value={integer(t.attended)} detail={`${percent(share(t.attended, t.arrived))} de quem chegou`} />
        <Figure focus label="Foram embora sem atendimento" value={integer(t.walked_out)} detail={`${percent(share(t.walked_out, t.arrived))} de quem chegou`} />
        <Figure label="Não sei" value={integer(t.unknown)} detail="sumiram da imagem no meio da área" />
        <Figure label="Espera média" value={waitText(t.wait_avg)} detail={`maior: ${waitText(t.wait_max)}`} />
        <Figure
          label="Vendas no mesmo tempo"
          value={integer(t.sales)}
          detail={`${brl(t.revenue)}${t.attended > 0 ? `, ${integer((100 * t.sales) / t.attended)} para cada 100 atendidos` : ""}`}
        />
        {door && <Figure label="Entraram pela porta" value={integer(t.entered)} detail={`${integer(t.left)} saíram`} />}
        {door && (
          <Figure
            label="Entradas que viraram venda"
            value={percent(share(t.door_sales, t.entered))}
            detail={`${integer(t.door_sales)} vendas no tempo em que a porta foi contada`}
          />
        )}
      </div>

      <p className={styles.hint}>
        As vendas são só as feitas enquanto um celular contava no balcão ({workedText(t.seconds)} no período). Entram todas as do caixa, com entregas e quem
        foi direto pagar: compare a tendência, não uma a uma.
      </p>

      <div className={styles.grid}>
        <CrossTable
          title="Por hora do dia"
          hint="Onde o balcão perde mais gente."
          first="Hora"
          rows={data.hours}
          name={(row) => `${row.hour}h`}
        />
        {data.days.length > 1 && (
          <CrossTable title="Por dia" hint="Do mais novo para o mais antigo." first="Dia" rows={[...data.days].reverse()} name={(row) => fullDate(row.day)} />
        )}
        {data.branches.length > 1 && (
          <CrossTable
            title="Por filial"
            hint="Toque na filial para ver só ela."
            first="Filial"
            rows={data.branches}
            name={(row) => row.name}
            onPick={(row) => navigate({ filial: row.branch_id })}
          />
        )}

        <section className={styles.block}>
          <div className={styles.blockHead}>
            <h2>Foram embora sem atendimento</h2>
            <p className={styles.hint}>
              {data.walk_outs.length < t.walked_out ? `Os ${data.walk_outs.length} mais novos.` : ""} Havia atendente livre: {integer(data.reasons.free)}.
              Ocupados: {integer(data.reasons.busy)}. Sem atendente: {integer(data.reasons.none)}.
            </p>
          </div>
          {data.walk_outs.length === 0 ? (
            <p className={styles.hint}>Ninguém no período.</p>
          ) : (
            <div className={styles.tableWrap}>
              <table className={styles.table}>
                <thead>
                  <tr>
                    <th>Chegou</th>
                    <th>Esperou</th>
                    <th>No balcão</th>
                  </tr>
                </thead>
                <tbody>
                  {data.walk_outs.map((row) => (
                    <tr key={row.id}>
                      <td>
                        {clock(row.at)}
                        <span className={styles.sub}>
                          {row.device}, {row.branch}
                        </span>
                      </td>
                      <td>{waitText(row.waited)}</td>
                      <td>{REASONS[row.staff]}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>

        {data.devices.length > 0 && (
          <section className={styles.block}>
            <div className={styles.blockHead}>
              <h2>Celulares agora</h2>
              <p className={styles.hint}>
                Bateria e temperatura ficam em <Link href="/terminais">Terminais</Link>.
              </p>
            </div>
            <div className={styles.tableWrap}>
              <table className={styles.table}>
                <thead>
                  <tr>
                    <th>Celular</th>
                    <th>Situação</th>
                    <th>Esperando</th>
                    <th>Atendentes</th>
                  </tr>
                </thead>
                <tbody>
                  {data.devices.map((row) => (
                    <tr key={row.id}>
                      <td>
                        {row.name}
                        <span className={styles.sub}>
                          {row.station ? `${STATION[row.station]}, ` : ""}
                          {row.branch}
                        </span>
                      </td>
                      <td>
                        {STATES[row.state]}
                        {row.last_seen_at && <span className={styles.sub}>visto {clock(row.last_seen_at)}</span>}
                      </td>
                      <td>{row.state === "counting" ? integer(row.waiting) : "—"}</td>
                      <td>{row.state === "counting" ? integer(row.staff) : "—"}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </section>
        )}

        {door && (
          <section className={styles.block}>
            <div className={styles.blockHead}>
              <h2>Porta por dia</h2>
              <p className={styles.hint}>Quem entrou, quem saiu e as vendas do mesmo tempo.</p>
            </div>
            <div className={styles.tableWrap}>
              <table className={styles.table}>
                <thead>
                  <tr>
                    <th>Dia</th>
                    <th>Entraram</th>
                    <th>Saíram</th>
                    <th>Vendas</th>
                    <th>Viraram venda</th>
                  </tr>
                </thead>
                <tbody>
                  {[...data.days]
                    .reverse()
                    .filter((row) => row.door_seconds > 0 || row.entered > 0 || row.left > 0)
                    .map((row) => (
                      <tr key={row.day}>
                        <td>{dayMonth(row.day)}</td>
                        <td>{integer(row.entered)}</td>
                        <td>{integer(row.left)}</td>
                        <td>{integer(row.door_sales)}</td>
                        <td>{percent(share(row.door_sales, row.entered))}</td>
                      </tr>
                    ))}
                </tbody>
              </table>
            </div>
          </section>
        )}
      </div>
    </div>
  );
}
