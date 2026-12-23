import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { AutoRefresh } from "../../importacoes/ui";
import styles from "../../terminais/page.module.css";
import facts from "../catalog-sync.module.css";
import { ROUTINES, routineName, routineState, RUN_STATUS, type RoutineRow, type RunRow } from "./labels";
import { RoutineTable, RunTable } from "./list";

export const metadata: Metadata = { title: "Rotinas · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;
interface Board {
  now: string;
  from: string;
  to: string;
  routines: RoutineRow[];
  runs: RunRow[];
}

const DAY = /^\d{4}-\d{2}-\d{2}$/;
/** Dia (aaaa-mm-dd) no horário de Brasília. */
const dayOf = (value: Date) => value.toLocaleDateString("en-CA", { timeZone: "America/Sao_Paulo" });
const daysBefore = (day: string, count: number) => {
  const date = new Date(`${day}T12:00:00Z`);
  date.setUTCDate(date.getUTCDate() - count);
  return date.toISOString().slice(0, 10);
};
const when = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });
const one = (value: string | string[] | undefined) => (typeof value === "string" ? value : "");

export default function RoutinesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as rotinas...</p>}>
        <RoutinesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function RoutinesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/plataforma/rotinas");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as rotinas...</p>}>
      <RoutinesData user={user} searchParams={searchParams} />
    </Shell>
  );
}

async function RoutinesData({ user, searchParams }: { user: CurrentUser; searchParams: SearchParams }) {
  if (!user.platformAdmin) {
    return (
      <>
        <h1>Rotinas da plataforma</h1>
        <section className={styles.card}>
          <p>Esta área é só do administrador da plataforma.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const today = dayOf(new Date());
  const from = DAY.test(one(params.de)) ? one(params.de) : today;
  const to = DAY.test(one(params.ate)) && one(params.ate) >= from ? one(params.ate) : from > today ? from : today;
  const routine = one(params.rotina) in ROUTINES ? one(params.rotina) : "";
  const status = one(params.situacao) in RUN_STATUS ? one(params.situacao) : "";
  const query = new URLSearchParams({ from, to });
  if (routine) query.set("routine", routine);
  if (status) query.set("status", status);
  const result = await apiFetch<Board>(`/platform/routines?${query}`);
  if (!result.ok) redirectIfNeeded(result.error, "/plataforma/rotinas");
  const weekAgo = daysBefore(today, 6);

  const routines = result.ok ? result.data.routines : [];
  const runs = result.ok ? result.data.runs : [];
  const on = routines.filter((row) => row.last_seen_at !== null);
  const daily = on.filter((row) => row.kind === "daily");
  const attention = routines.filter((row) => routineState(row).attention);
  const next = daily
    .filter((row) => row.next_run_at && row.last_run?.status !== "running")
    .sort((a, b) => (a.next_run_at as string).localeCompare(b.next_run_at as string))[0];
  const running = routines.some((row) => row.last_run?.status === "running");

  return (
    <>
      {running && <AutoRefresh />}
      <div className={styles.header}>
        <h1>Rotinas da plataforma</h1>
        <Link href="/plataforma">Voltar para a plataforma</Link>
      </div>
      <section className={styles.card}>
        <p className={styles.hint}>
          As rotinas de manutenção rodam uma vez ao dia, de madrugada (horário de Brasília), uma depois da outra. Se o
          servidor estava fora do ar na hora, rodam assim que ele volta. As filas (e-mail, notas, avisos, tarefas)
          continuam o tempo todo, e só aparecem na lista de execuções quando fizeram alguma coisa ou falharam.
        </p>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && (
          <dl className={facts.facts}>
            <div>
              <dt>Diárias feitas hoje</dt>
              <dd>
                {daily.filter((row) => row.done_today).length} de {daily.length}
              </dd>
            </div>
            <div>
              <dt>Falhas hoje</dt>
              <dd className={routines.some((row) => row.failed_today > 0) ? styles.warning : undefined}>
                {routines.reduce((sum, row) => sum + row.failed_today, 0).toLocaleString("pt-BR")}
              </dd>
            </div>
            <div>
              <dt>Pedem atenção</dt>
              <dd className={attention.length > 0 ? styles.warning : undefined}>{attention.length}</dd>
            </div>
            <div>
              <dt>Próxima execução</dt>
              <dd>{next ? when(next.next_run_at as string) : "—"}</dd>
              {next && <small className={styles.hint}>{routineName(next.code)}</small>}
            </div>
          </dl>
        )}
        {attention.length > 0 && (
          <p className={styles.warning} role="status">
            Pedem atenção: {attention.map((row) => `${routineName(row.code)} (${routineState(row).text.toLowerCase()})`).join("; ")}.
          </p>
        )}
        {result.ok && <RoutineTable rows={routines} userId={user.userId} />}
      </section>
      <section className={styles.card}>
        <h2>Execuções</h2>
        <form method="get" className={styles.inline}>
          <label>
            Rotina
            <select name="rotina" defaultValue={routine} key={`r${routine}`}>
              <option value="">Todas</option>
              {Object.entries(ROUTINES).map(([code, { name }]) => (
                <option key={code} value={code}>
                  {name}
                </option>
              ))}
            </select>
          </label>
          <label>
            Situação
            <select name="situacao" defaultValue={status} key={`s${status}`}>
              <option value="">Todas</option>
              {Object.entries(RUN_STATUS).map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <label>
            De
            <input type="date" name="de" defaultValue={from} key={`d${from}`} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={to} key={`a${to}`} />
          </label>
          <button type="submit">Filtrar</button>
          <Link href="/plataforma/rotinas">Hoje</Link>
          <Link href={`/plataforma/rotinas?de=${weekAgo}&ate=${today}`}>Últimos 7 dias</Link>
          <Link href={`/plataforma/rotinas?de=${weekAgo}&ate=${today}&situacao=failed`}>Só as falhas da semana</Link>
        </form>
        {result.ok && runs.length >= 2000 && (
          <p className={styles.hint}>Mostrando as 2.000 execuções mais recentes do período. Diminua o período ou escolha uma rotina para ver as outras.</p>
        )}
        {result.ok && <RunTable rows={runs} userId={user.userId} resetKey={`${from}|${to}|${routine}|${status}`} />}
      </section>
    </>
  );
}
