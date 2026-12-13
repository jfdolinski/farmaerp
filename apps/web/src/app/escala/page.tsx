import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import base from "../terminais/page.module.css";
import { addDays, addMonths, dayMonth, isDateText, mondayOf, monthLabel, monthRange, monthStart, type ScheduleGrid } from "./format";
import { GridBoard } from "./grade";
import styles from "./grade.module.css";

export const metadata: Metadata = { title: "Escala da equipe · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export default function SchedulePage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={base.page}>
      <Suspense fallback={<p className={base.hint}>Carregando a escala...</p>}>
        <ScheduleContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ScheduleContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/escala");
  return (
    <Shell user={user} loading={<p className={base.hint}>Carregando a escala...</p>}>
      <ScheduleData searchParams={searchParams} user={user} />
    </Shell>
  );
}

/** Hoje no horário de Brasília, como AAAA-MM-DD. */
const todayText = () => new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());

async function ScheduleData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "schedule.manage")) {
    return (
      <>
        <h1>Escala da equipe</h1>
        <section className={base.card}>
          <p>Você não tem permissão para montar a escala.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const branch = typeof params.filial === "string" && /^[0-9a-f-]{36}$/i.test(params.filial) ? params.filial : "";
  const view = params.vista === "mes" ? "mes" : "semana";
  const today = todayText();
  const anchor = isDateText(params.data) ? params.data : today;
  const range = view === "mes" ? monthRange(anchor) : { from: mondayOf(anchor), days: 7 };

  const result = await apiFetch<ScheduleGrid>(`/admin/schedule/grid?from=${range.from}&days=${range.days}${branch ? `&branch=${branch}` : ""}`);
  if (!result.ok) redirectIfNeeded(result.error, "/escala");
  const grid = result.ok ? result.data : null;

  const href = (changes: { vista?: string; data?: string }) => {
    const query = new URLSearchParams({ vista: changes.vista ?? view, data: changes.data ?? anchor });
    if (grid ?? branch) query.set("filial", grid?.branch.id ?? branch);
    return `/escala?${query.toString()}`;
  };
  const step = (direction: number) => (view === "mes" ? addMonths(anchor, direction) : addDays(mondayOf(anchor), direction * 7));
  const title = view === "mes" ? monthLabel(anchor) : `Semana de ${dayMonth(range.from)} a ${dayMonth(addDays(range.from, 6))}`;

  return (
    <>
      <h1>Escala da equipe</h1>
      {!result.ok && <ErrorNotice error={result.error} />}
      <section className={base.card}>
        <div className={styles.nav}>
          <h2>
            {title}
            {grid ? ` · ${grid.branch.name}` : ""}
          </h2>
          <nav className={styles.navLinks} aria-label="Período da escala">
            <Link href={href({ data: step(-1) })}>← {view === "mes" ? "Mês anterior" : "Semana anterior"}</Link>
            <Link href={href({ data: today })}>Hoje</Link>
            <Link href={href({ data: step(1) })}>{view === "mes" ? "Próximo mês" : "Próxima semana"} →</Link>
            <Link href={href({ vista: "semana" })} aria-current={view === "semana" ? "page" : undefined}>
              Semana
            </Link>
            <Link href={href({ vista: "mes", data: monthStart(anchor) })} aria-current={view === "mes" ? "page" : undefined}>
              Mês
            </Link>
          </nav>
        </div>
        {grid && grid.branches.length > 1 && (
          <form method="get" className={base.inline}>
            <input type="hidden" name="vista" value={view} />
            <input type="hidden" name="data" value={anchor} />
            <label>
              Filial
              <select name="filial" defaultValue={grid.branch.id}>
                {grid.branches.map((item) => (
                  <option key={item.id} value={item.id}>
                    {item.name}
                  </option>
                ))}
              </select>
            </label>
            <button type="submit">Abrir</button>
          </form>
        )}
        {grid && grid.setting.coupon_capacity.length > 0 && (
          <p className={base.hint}>
            {grid.coupon_goals.length > 0
              ? `Meta de cupons: ${grid.coupon_goals.map((goal) => `${Number(goal.amount).toLocaleString("pt-BR")} em ${monthLabel(goal.month).toLowerCase()}`).join(" e ")}. `
              : grid.has_history
                ? "Sem meta de cupons neste mês: a necessidade usa a média das últimas 8 semanas. "
                : "Sem meta de cupons e sem vendas recentes: a grade cobra só o piso. "}
            {grid.coupon_goals.length > 0 &&
              (grid.has_history ? "A meta é repartida pelo movimento das últimas 8 semanas." : "Sem vendas recentes, a meta é repartida por igual nas horas abertas.")}
          </p>
        )}
        {grid && !grid.configured && (
          <p className={base.warning}>
            Esta filial ainda não gravou as regras da escala; a conferência usa o padrão. <Link href={`/escala/cadastros?filial=${grid.branch.id}`}>Abrir Turnos e regras</Link>
          </p>
        )}
      </section>
      {grid && <GridBoard key={`${grid.branch.id}-${grid.from}-${view}`} grid={grid} view={view} month={monthStart(anchor)} today={today} />}
    </>
  );
}
