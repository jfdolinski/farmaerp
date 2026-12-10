import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { pointsText, type TaskRanking } from "../format";

export const metadata: Metadata = { title: "Ranking das tarefas · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export default function TaskRankingPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando o ranking...</p>}>
        <TaskRankingContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function TaskRankingContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/tarefas/ranking");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando o ranking...</p>}>
      <TaskRankingData searchParams={searchParams} />
    </Shell>
  );
}

async function TaskRankingData({ searchParams }: { searchParams: SearchParams }) {
  const raw = await searchParams;
  const one = (name: string) => (typeof raw[name] === "string" ? (raw[name] as string) : "");
  const query = new URLSearchParams();
  if (/^\d{4}-\d{2}$/.test(one("mes"))) query.set("month", one("mes"));
  if (/^[0-9a-f-]{36}$/i.test(one("filial"))) query.set("branch", one("filial"));
  const result = await apiFetch<TaskRanking>(`/tasks/ranking?${query}`);
  if (!result.ok) redirectIfNeeded(result.error, "/tarefas/ranking");
  const data = result.ok ? result.data : null;

  return (
    <>
      <h1>Ranking das tarefas</h1>
      <p className={styles.hint}>
        Pontos de cada pessoa nas tarefas finalizadas no mês. Cada tarefa vale os pontos da rotina: tudo se foi feita no prazo, a metade se
        atrasou, vezes a nota do gerente (5 estrelas mantêm tudo). Enquanto não é avaliada, conta com nota cheia.
      </p>
      <section className={styles.card}>
        <form method="get" className={styles.inline}>
          <label>
            Mês
            <input type="month" name="mes" defaultValue={data?.month ?? one("mes")} />
          </label>
          {data && data.branches.length > 1 && (
            <label>
              Filial
              <select name="filial" defaultValue={query.get("branch") ?? ""}>
                <option value="">Todas</option>
                {data.branches.map((branch) => (
                  <option key={branch.id} value={branch.id}>
                    {branch.name}
                  </option>
                ))}
              </select>
            </label>
          )}
          <button type="submit">Filtrar</button>
        </form>
      </section>
      {!result.ok && <ErrorNotice error={result.error} />}
      {data && (
        <section className={styles.card}>
          {data.unrated > 0 && (
            <p className={styles.warning}>
              {data.unrated} {data.unrated === 1 ? "tarefa finalizada ainda sem avaliação" : "tarefas finalizadas ainda sem avaliação"} neste mês: avalie no{" "}
              <Link href="/tarefas/acompanhamento?situacao=done">acompanhamento</Link>.
            </p>
          )}
          {data.rows.length === 0 ? (
            <p className={styles.hint}>Nenhuma tarefa finalizada neste mês.</p>
          ) : (
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Posição</th>
                    <th>Pessoa</th>
                    <th>Pontos</th>
                    <th>Finalizadas</th>
                    {data.detailed && (
                      <>
                        <th>No prazo</th>
                        <th>Com atraso</th>
                        <th>Nota média</th>
                      </>
                    )}
                  </tr>
                </thead>
                <tbody>
                  {data.rows.map((row, index) => (
                    <tr key={row.user_id}>
                      <td>{index + 1}º</td>
                      <td>
                        {row.name}
                        {row.user_id === data.me && <span className={styles.hint}> (você)</span>}
                      </td>
                      <td>
                        <strong>{pointsText(row.points)}</strong>
                      </td>
                      <td>{row.done}</td>
                      {data.detailed && (
                        <>
                          <td>{row.on_time}</td>
                          <td>{row.late}</td>
                          <td>
                            {row.average_rating == null ? <span className={styles.hint}>sem avaliação</span> : pointsText(row.average_rating)}
                            {(row.rated ?? 0) > 0 && (row.rated ?? 0) < row.done && (
                              <small className={styles.hint}> ({row.rated} de {row.done} avaliadas)</small>
                            )}
                          </td>
                        </>
                      )}
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>
      )}
    </>
  );
}
