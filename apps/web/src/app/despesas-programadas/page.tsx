import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { brl } from "../contas-a-pagar/format";
import { type ExpenseOptions, type ExpenseSchedule, monthText } from "../despesas/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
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
        Contas que se repetem todo mês (aluguel, energia, contador). O sistema gera sozinho a <Link href="/despesas">despesa</Link> de cada
        mês, com o título no contas a pagar, até 35 dias antes do vencimento. Valor variável nasce como estimativa, marcado &quot;valor a
        confirmar&quot;, para ajustar quando a fatura chegar. Mudanças valem para as próximas despesas geradas.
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
      {schedules.ok && (
        <section className={styles.card}>
          {schedules.data.length === 0 && <p className={styles.hint}>Nenhuma despesa programada ainda.</p>}
          {schedules.data.length > 0 && (
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Tipo</th>
                    <th>Fornecedor</th>
                    <th>Vence no dia</th>
                    <th>Valor</th>
                    <th>Vigência</th>
                    <th>Situação</th>
                  </tr>
                </thead>
                <tbody>
                  {schedules.data.map((schedule) => (
                    <tr key={schedule.id}>
                      <td>
                        {schedule.type_name}
                        {schedule.description && <small className={styles.hint}> {schedule.description}</small>}
                        {schedule.sender_email && <small className={styles.hint}> fatura por e-mail de {schedule.sender_email}</small>}
                      </td>
                      <td>
                        {schedule.supplier_name}
                        <small className={styles.hint}>
                          {" "}
                          {schedule.allocations.length > 0
                            ? `paga ${schedule.branch_name}; rateio ${schedule.allocations.map((item) => `${item.branch_name} ${item.percent.toLocaleString("pt-BR")}%`).join(", ")}`
                            : schedule.branch_name}
                        </small>
                      </td>
                      <td>{schedule.due_day}</td>
                      <td>
                        {brl(schedule.amount)}
                        <small className={styles.hint}> {schedule.amount_kind === "fixed" ? "fixo" : "variável"}</small>
                      </td>
                      <td>
                        de {monthText(schedule.starts_on)}
                        {schedule.ends_on ? ` até ${monthText(schedule.ends_on)}` : ", sem fim"}
                        {schedule.last_competence && <small className={styles.hint}> última gerada: {monthText(schedule.last_competence)}</small>}
                      </td>
                      <td>
                        <span className={`${styles.badge} ${schedule.is_active ? styles.active : styles.revoked}`}>
                          {schedule.is_active ? "Ativa" : "Desativada"}
                        </span>
                        {options.ok && (
                          <details>
                            <summary>Alterar</summary>
                            <ScheduleForm options={options.data} schedule={schedule} month={month} />
                          </details>
                        )}
                      </td>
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
