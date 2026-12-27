import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser } from "@/lib/api";
import { Shell } from "../../app-header";
import type { ExpenseOptions } from "../../despesas/format";
import { ExpenseForm } from "../../despesas/expense-form";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";

export const metadata: Metadata = { title: "Novo título a pagar · Suri" };

export default function NewPayablePage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando...</p>}>
        <NewPayableContent />
      </Suspense>
    </main>
  );
}

async function NewPayableContent() {
  const user = await requireUser("/contas-a-pagar/novo");
  const allowed = can(user, "expenses.manage");
  const options = allowed ? await apiFetch<ExpenseOptions>("/admin/expenses/options") : null;
  if (options && !options.ok) redirectIfNeeded(options.error, "/contas-a-pagar/novo");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando...</p>}>
      <div className={styles.header}>
        <h1>Novo título a pagar</h1>
        <Link href="/contas-a-pagar">Voltar para as contas a pagar</Link>
      </div>
      <section className={styles.card}>
        {!options && <p>Você não tem permissão para lançar títulos a pagar.</p>}
        {options && !options.ok && <ErrorNotice error={options.error} />}
        {options?.ok && <ExpenseForm options={options.data} payable />}
      </section>
    </Shell>
  );
}
