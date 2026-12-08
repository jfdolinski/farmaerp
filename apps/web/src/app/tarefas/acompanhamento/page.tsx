import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import Link from "next/link";
import { TaskAnswers, TaskRating } from "../details";
import { SITUATION_LABELS, type TaskBoard, whenText } from "../format";
import { AutoRefresh, CancelTaskForm, RateTaskForm } from "../ui";

export const metadata: Metadata = { title: "Acompanhamento das tarefas · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

const STATUS_OPTIONS = [
  ["all", "Todas"],
  ["open", "Em aberto"],
  ["late", "Com atraso"],
  ["done", "Finalizadas"],
  ["cancelled", "Canceladas"],
] as const;

export default function TaskBoardPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as tarefas...</p>}>
        <TaskBoardContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function TaskBoardContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/tarefas/acompanhamento");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as tarefas...</p>}>
      <TaskBoardData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function TaskBoardData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "tasks.review")) {
    return (
      <>
        <h1>Acompanhamento das tarefas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para acompanhar as tarefas da equipe.</p>
        </section>
      </>
    );
  }
  const raw = await searchParams;
  const one = (name: string) => (typeof raw[name] === "string" ? (raw[name] as string) : "");
  const query = new URLSearchParams();
  if (/^\d{4}-\d{2}-\d{2}$/.test(one("de"))) query.set("from", one("de"));
  if (/^\d{4}-\d{2}-\d{2}$/.test(one("ate"))) query.set("to", one("ate"));
  if (/^[0-9a-f-]{36}$/i.test(one("filial"))) query.set("branch", one("filial"));
  const status = STATUS_OPTIONS.some(([value]) => value === one("situacao")) ? one("situacao") : "all";
  query.set("status", status);
  const result = await apiFetch<TaskBoard>(`/admin/tasks?${query}`);
  if (!result.ok) redirectIfNeeded(result.error, "/tarefas/acompanhamento");
  const data = result.ok ? result.data : null;

  return (
    <>
      <AutoRefresh />
      <h1>Acompanhamento das tarefas</h1>
      <p className={styles.hint}>Tarefas marcadas no período, nas filiais que você acompanha. A atrasada continua aqui até ser feita ou cancelada. Avalie as finalizadas:
        a nota ajusta os pontos do <Link href="/tarefas/ranking">ranking</Link>.
      </p>
      <section className={styles.card}>
        <form method="get" className={styles.inline}>
          <label>
            De
            <input type="date" name="de" defaultValue={data?.from ?? one("de")} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={data?.to ?? one("ate")} />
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
          <label>
            Situação
            <select name="situacao" defaultValue={status}>
              {STATUS_OPTIONS.map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!result.ok && result.error.code === "FA005" && <p className={styles.hint}>O período pode ter no máximo 92 dias.</p>}
      </section>
      {!result.ok && <ErrorNotice error={result.error} />}
      {data && (
        <section className={styles.card}>
          <p className={styles.inline}>
            <strong>{data.summary.total} no período</strong>
            <span>{data.summary.pending} pendentes</span>
            <span>{data.summary.in_progress} em andamento</span>
            <span className={data.summary.late > 0 ? styles.warning : undefined}>{data.summary.late} atrasadas</span>
            <span>
              {data.summary.done} finalizadas{data.summary.done_late > 0 ? ` (${data.summary.done_late} com atraso)` : ""}
            </span>
            <span>{data.summary.cancelled} canceladas</span>
          </p>
          {data.rows.length === 0 ? (
            <p className={styles.hint}>Nenhuma tarefa neste filtro.</p>
          ) : (
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Marcada para</th>
                    <th>Tarefa</th>
                    <th>Situação</th>
                    <th>Quem fez</th>
                    <th>Preenchimento</th>
                  </tr>
                </thead>
                <tbody>
                  {data.rows.map((task) => (
                    <tr key={task.id}>
                      <td>{whenText(task.scheduled_at)}</td>
                      <td>
                        {task.title}
                        <small className={styles.hint}>
                          {" "}
                          {task.branch_name} · {task.role_names.join(", ")}
                        </small>
                        {(task.status === "done" || task.status === "in_progress") && (
                          <details className={styles.reason}>
                            <summary>Ver o que foi preenchido</summary>
                            <TaskAnswers task={task} />
                          </details>
                        )}
                        <TaskRating task={task} />
                        {task.status === "done" && task.can_review && !task.mine && <RateTaskForm key={`${task.rating}-${task.rating_comment}`} task={task} />}
                        {task.status === "cancelled" && (
                          <p className={styles.hint}>
                            Cancelada por {task.cancelled_by_name ?? "gerente"} em {whenText(task.cancelled_at)}: {task.cancel_reason}
                          </p>
                        )}
                        {(task.status === "pending" || task.status === "in_progress") && task.can_review && <CancelTaskForm task={task} />}
                      </td>
                      <td>
                        <span className={`${styles.badge} ${task.situation === "late" ? styles.blocked : task.situation === "done" ? styles.active : task.situation === "cancelled" ? styles.revoked : styles.pending}`}>
                          {SITUATION_LABELS[task.situation]}
                        </span>
                        {task.finished_late && <small className={styles.warning}> finalizada com atraso</small>}
                        {task.situation === "late" && (
                          <small className={styles.hint}> {task.status === "pending" ? `era para começar até ${whenText(task.start_limit_at)}` : `prazo ${whenText(task.due_at)}`}</small>
                        )}
                      </td>
                      <td>
                        {task.started_by_name ?? <span className={styles.hint}>ninguém iniciou</span>}
                        {task.started_at && <small className={styles.hint}> início {whenText(task.started_at)}</small>}
                        {task.finished_at && <small className={styles.hint}> · fim {whenText(task.finished_at)}</small>}
                      </td>
                      <td>{task.percent}%</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
          {data.rows.length === 500 && <p className={styles.hint}>Mostrando as 500 mais recentes: diminua o período para ver as demais.</p>}
        </section>
      )}
    </>
  );
}
