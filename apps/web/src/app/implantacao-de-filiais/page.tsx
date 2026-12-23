import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import type { ExpenseOptions } from "../despesas/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { ExpenseItems } from "./items";
import { BranchTable } from "./list";
import { type Onboarding, type OnboardingBranch, progress } from "./logic";

export const metadata: Metadata = { title: "Implantação de filiais · Suri" };

type SearchParams = Promise<{ filial?: string | string[] }>;

/** O que falta para cada filial funcionar. Primeira etapa: as despesas obrigatórias. */
export default function BranchOnboardingPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a implantação...</p>}>
        <BranchOnboardingContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function BranchOnboardingContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/implantacao-de-filiais");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a implantação...</p>}>
      <BranchOnboardingData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function BranchOnboardingData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "expenses.configure")) {
    return (
      <>
        <h1>Implantação de filiais</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para configurar as despesas das filiais.</p>
        </section>
      </>
    );
  }
  const [{ filial }, result] = await Promise.all([searchParams, apiFetch<Onboarding>("/admin/branch-onboarding")]);
  if (!result.ok) {
    redirectIfNeeded(result.error, "/implantacao-de-filiais");
    return (
      <>
        <h1>Implantação de filiais</h1>
        <ErrorNotice error={result.error} />
      </>
    );
  }
  const { branches, month } = result.data;
  const branch = branches.find((item) => item.id === filial);
  if (branch) return <BranchDetail branch={branch} month={month} />;
  const nothingRequired = branches.every((item) => item.expenses.length === 0);
  return (
    <>
      <h1>Implantação de filiais</h1>
      <p className={styles.hint}>
        O que cada filial precisa ter cadastrado para funcionar. Por enquanto, as despesas obrigatórias, que você escolhe em{" "}
        <Link href="/tipos-de-despesa">Tipos de despesa</Link>.
      </p>
      {nothingRequired ? (
        <section className={styles.card}>
          <p>
            Nenhuma despesa é obrigatória ainda. Marque as que toda filial precisa ter em{" "}
            <Link href="/tipos-de-despesa">Tipos de despesa</Link>.
          </p>
        </section>
      ) : (
        <BranchTable rows={branches} userId={user.userId} />
      )}
    </>
  );
}

async function BranchDetail({ branch, month }: { branch: OnboardingBranch; month: string }) {
  const options = await apiFetch<ExpenseOptions>("/admin/expenses/options");
  if (!options.ok) redirectIfNeeded(options.error, "/implantacao-de-filiais");
  const { done, total } = progress(branch);
  return (
    <>
      <p className={styles.hint}>
        <Link href="/implantacao-de-filiais">← Todas as filiais</Link>
      </p>
      <h1>Implantação de {branch.name}</h1>
      <section className={styles.card}>
        <h2>Despesas obrigatórias</h2>
        <p className={styles.hint}>
          {total === 0
            ? "Nenhuma despesa é obrigatória ainda."
            : `${done} de ${total} resolvidas. Vigente é a despesa programada que vale neste mês; despesa avulsa não conta.`}
        </p>
        {options.ok ? <ExpenseItems branch={branch} options={options.data} month={month} /> : <ErrorNotice error={options.error} />}
      </section>
    </>
  );
}
