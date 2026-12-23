import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import type { ExpenseOptions, ExpenseSchedule } from "../despesas/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { ScheduleTable } from "./list";
import { ScheduleForm } from "./ui";

export const metadata: Metadata = { title: "Despesas programadas · Suri" };

export default function ExpenseSchedulesPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as despesas programadas...</p>}>
        <ExpenseSchedulesContent />
      </Suspense>
    </main>
  );
}

async function ExpenseSchedulesContent() {
  const user = await requireUser("/despesas-programadas");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as despesas programadas...</p>}>
      <ExpenseSchedulesData user={user} />
    </Shell>
  );
}

async function ExpenseSchedulesData({ user }: { user: CurrentUser }) {
  if (!can(user, "expenses.configure")) {
    return (
      <>
        <h1>Despesas programadas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para programar despesas.</p>
        </section>
      </>
    );
  }
  const [schedules, options] = await Promise.all([
    apiFetch<ExpenseSchedule[]>("/admin/expense-schedules"),
    apiFetch<ExpenseOptions>("/admin/expenses/options"),
  ]);
  if (!schedules.ok) redirectIfNeeded(schedules.error, "/despesas-programadas");
  const month = options.ok ? options.data.today.slice(0, 7) : "";
  return (
    <>
      <h1>Despesas programadas</h1>
      <p className={styles.hint}>
        Contas que se repetem todo mês (aluguel, energia, contador). Ao salvar, o sistema já lança a <Link href="/despesas">despesa</Link> do
        mês atual e a do próximo, se vencer em até 35 dias, com o título no contas a pagar; as seguintes entram sozinhas. Se a conta deste
        mês já foi paga, comece pelo mês que vem. Valor variável nasce como estimativa, marcado &quot;valor a confirmar&quot;, para ajustar
        quando a fatura chegar. Mudanças valem para as próximas despesas geradas.
      </p>
      {!schedules.ok && <ErrorNotice error={schedules.error} />}
      {options.ok && (
        <section className={styles.card}>
          <details>
            <summary>Nova programação</summary>
            <ScheduleForm options={options.data} month={month} />
          </details>
        </section>
      )}
      {schedules.ok && <ScheduleTable rows={schedules.data} options={options.ok ? options.data : null} month={month} userId={user.userId} />}
    </>
  );
}
