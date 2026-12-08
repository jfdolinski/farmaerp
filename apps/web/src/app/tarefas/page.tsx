import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { TaskAnswers, TaskRating } from "./details";
import { minutesText, type MyTasks, pointsText, SITUATION_LABELS, type Task, whenText } from "./format";
import { AutoRefresh, StartTaskForm, TaskForm } from "./ui";

export const metadata: Metadata = { title: "Minhas tarefas · Suri" };

export default function MyTasksPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as tarefas...</p>}>
        <MyTasksContent />
      </Suspense>
    </main>
  );
}

async function MyTasksContent() {
  const user = await requireUser("/tarefas");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as tarefas...</p>}>
      <MyTasksData user={user} />
    </Shell>
  );
}

function Situation({ task }: { task: Task }) {
  return <span className={`${styles.badge} ${task.situation === "late" ? styles.blocked : task.situation === "done" ? styles.active : styles.pending}`}>{SITUATION_LABELS[task.situation]}</span>;
}

/** Cabeçalho comum: título, situação, filial, horário, prazo, pontos e percentual. */
function TaskHeader({ task }: { task: Task }) {
  return (
    <>
      <h2>
        {task.title} <Situation task={task} />
      </h2>
      <p className={styles.hint}>
        {task.branch_name} · marcada para {whenText(task.scheduled_at)} · vale {task.points} {task.points === 1 ? "ponto" : "pontos"}
      </p>
      {task.description && <p>{task.description}</p>}
    </>
  );
}

async function MyTasksData({ user }: { user: CurrentUser }) {
  const result = await apiFetch<MyTasks>("/tasks/mine");
  if (!result.ok) redirectIfNeeded(result.error, "/tarefas");
  const data = result.ok ? result.data : null;
  const running = data?.open.filter((task) => task.status === "in_progress" && task.mine) ?? [];
  const waiting = data?.open.filter((task) => task.status === "pending") ?? [];

  return (
    <>
      <AutoRefresh />
      <h1>Minhas tarefas</h1>
      <p className={styles.hint}>
        Tarefas dos seus perfis nas suas filiais. Quem toca em Iniciar fica responsável e o prazo para finalizar começa a contar.
        {can(user, "tasks.review") && (
          <>
            {" "}
            Para ver as de toda a equipe, abra o <Link href="/tarefas/acompanhamento">acompanhamento</Link>.
          </>
        )}
      </p>
      {data && (
        <p>
          <strong>Neste mês: {pointsText(data.month.points)} pontos</strong> em {data.month.done} {data.month.done === 1 ? "tarefa finalizada" : "tarefas finalizadas"}.
          <small className={styles.hint}> No prazo vale tudo, com atraso a metade; a nota do gerente ajusta os pontos.</small>
        </p>
      )}
      {!result.ok && <ErrorNotice error={result.error} />}
      {data && running.length === 0 && waiting.length === 0 && (
        <section className={styles.card}>
          <p className={styles.hint}>Nenhuma tarefa para fazer agora. As novas aparecem aqui no horário marcado.</p>
        </section>
      )}
      {running.map((task) => (
        <section key={task.id} className={styles.card}>
          <TaskHeader task={task} />
          <p className={task.situation === "late" ? styles.warning : undefined}>
            {task.situation === "late" ? "Atrasada: finalize assim que puder. Prazo: " : "Finalize até "}
            {whenText(task.due_at)}
          </p>
          <p>
            <progress value={task.percent} max={100} aria-label="Preenchimento" /> {task.percent}% preenchido
          </p>
          <TaskForm task={task} />
        </section>
      ))}
      {waiting.map((task) => (
        <section key={task.id} className={styles.card}>
          <TaskHeader task={task} />
          <p className={task.situation === "late" ? styles.warning : undefined}>
            {task.situation === "late" ? `Atrasada: era para começar até ${whenText(task.start_limit_at)}.` : `Comece até ${whenText(task.start_limit_at)}.`} Depois de iniciar,
            você tem {minutesText(task.duration_minutes)} para finalizar.
          </p>
          <StartTaskForm task={task} />
        </section>
      ))}
      {data && data.done.length > 0 && (
        <section className={styles.card}>
          <h2>Finalizadas nos últimos 7 dias</h2>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Finalizada em</th>
                  <th>Tarefa</th>
                  <th>Preenchimento</th>
                </tr>
              </thead>
              <tbody>
                {data.done.map((task) => (
                  <tr key={task.id}>
                    <td>
                      {whenText(task.finished_at)}
                      {task.finished_late && <small className={styles.warning}> com atraso</small>}
                    </td>
                    <td>
                      {task.title}
                      <small className={styles.hint}> {task.branch_name}</small>
                      <TaskRating task={task} />
                      <details className={styles.reason}>
                        <summary>Ver o que foi preenchido</summary>
                        <TaskAnswers task={task} />
                      </details>
                    </td>
                    <td>{task.percent}%</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>
      )}
    </>
  );
}
