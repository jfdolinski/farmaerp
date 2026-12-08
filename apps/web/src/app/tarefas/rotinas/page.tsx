import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { frequencyText, minutesText, type RoutineList, whenText } from "../format";
import { RoutineForm } from "../ui";

export const metadata: Metadata = { title: "Rotinas de tarefas · Suri" };

export default function RoutinesPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as rotinas...</p>}>
        <RoutinesContent />
      </Suspense>
    </main>
  );
}

async function RoutinesContent() {
  const user = await requireUser("/tarefas/rotinas");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as rotinas...</p>}>
      <RoutinesData user={user} />
    </Shell>
  );
}

async function RoutinesData({ user }: { user: CurrentUser }) {
  if (!can(user, "tasks.configure")) {
    return (
      <>
        <h1>Rotinas de tarefas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para cadastrar as rotinas de tarefas.</p>
        </section>
      </>
    );
  }
  const result = await apiFetch<RoutineList>("/admin/task-routines");
  if (!result.ok) redirectIfNeeded(result.error, "/tarefas/rotinas");
  const data = result.ok ? result.data : null;
  const today = new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());

  return (
    <>
      <h1>Rotinas de tarefas</h1>
      <p className={styles.hint}>
        Cada rotina gera, na frequência marcada, uma tarefa por filial para quem tem um dos perfis. Mudar a rotina vale para as próximas
        tarefas; as que já nasceram ficam como estavam.
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {data && (
        <section className={styles.card}>
          <details className={styles.reason} open={data.routines.length === 0}>
            <summary>Nova rotina</summary>
            <RoutineForm options={data} today={today} />
          </details>
        </section>
      )}
      {data && data.routines.length === 0 && (
        <section className={styles.card}>
          <p className={styles.hint}>Nenhuma rotina cadastrada ainda.</p>
        </section>
      )}
      {data?.routines.map((routine) => (
        <section key={routine.id} className={styles.card}>
          <h2>
            {routine.title} <span className={`${styles.badge} ${routine.is_active ? styles.active : styles.revoked}`}>{routine.is_active ? "Ativa" : "Parada"}</span>
          </h2>
          <p>
            {frequencyText(routine)} · {routine.role_names.join(", ")} · {routine.branch_names.join(", ")}
          </p>
          <p className={styles.hint}>
            Tolerância para começar: {minutesText(routine.start_tolerance_minutes)} · prazo para finalizar: {minutesText(routine.duration_minutes)} · {routine.points}{" "}
            {routine.points === 1 ? "ponto" : "pontos"} · {routine.items.length} {routine.items.length === 1 ? "item" : "itens"} no checklist
            {routine.is_active && (routine.next_run_at ? ` · próxima: ${whenText(routine.next_run_at)}` : " · sem próxima data (fora da validade)")}
          </p>
          {routine.can_edit ? (
            <details className={styles.reason}>
              <summary>Alterar</summary>
              <RoutineForm options={data} routine={routine} today={today} />
            </details>
          ) : (
            <p className={styles.hint}>Esta rotina inclui filiais que você não administra: só quem cuida de todas pode alterar.</p>
          )}
        </section>
      ))}
    </>
  );
}
