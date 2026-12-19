import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import type { ExpenseMailList } from "../despesas/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { MailTable } from "./list";

export const metadata: Metadata = { title: "Faturas por e-mail · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export default function ExpenseMailsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as faturas...</p>}>
        <ExpenseMailsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ExpenseMailsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/faturas-por-email");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as faturas...</p>}>
      <ExpenseMailsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ExpenseMailsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "expenses.view") && !can(user, "expenses.manage")) {
    return (
      <>
        <h1>Faturas por e-mail</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as faturas das despesas.</p>
        </section>
      </>
    );
  }
  const raw = await searchParams;
  const all = raw.situacao === "all";
  const result = await apiFetch<ExpenseMailList>(`/admin/expenses/mails?status=${all ? "all" : "pending"}`);
  if (!result.ok) redirectIfNeeded(result.error, "/faturas-por-email");
  const data = result.ok ? result.data : null;

  return (
    <>
      <h1>Faturas por e-mail</h1>
      <p className={styles.hint}>
        Faturas que chegaram na caixa de e-mail da filial, de quem está cadastrado como remetente em uma{" "}
        <Link href="/despesas-programadas">despesa programada</Link>. A despesa sem baixa é atualizada sozinha; aqui fica o que precisa de
        alguém: fatura sem despesa, valor diferente em despesa que não muda mais e anexo que não deu para ler. O remetente de um e-mail pode
        ser forjado: confira o anexo antes de pagar.
      </p>
      <p className={styles.inline}>
        {all ? <Link href="/faturas-por-email">Só as pendentes</Link> : <strong>Pendentes{data ? ` (${data.pending})` : ""}</strong>}
        {all ? <strong>Todas (as 200 mais recentes)</strong> : <Link href="/faturas-por-email?situacao=all">Todas</Link>}
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {data && data.rows.length === 0 && (
        <section className={styles.card}>
          <p className={styles.hint}>{all ? "Nenhuma fatura chegou por e-mail ainda." : "Nada pendente: as faturas que chegaram já estão nas despesas."}</p>
        </section>
      )}
      {data && data.rows.length > 0 && <MailTable data={data} userId={user.userId} resetKey={all ? "all" : "pending"} />}
    </>
  );
}
