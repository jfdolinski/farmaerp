import type { Metadata } from "next";
import { connection } from "next/server";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import type { SuggestionOptions } from "./logic";
import { PurchaseSuggestion } from "./ui";
import styles from "../terminais/page.module.css";

export const metadata: Metadata = { title: "Sugestão de compra · Suri" };

type Search = Promise<{ filial?: string }>;
const PATH = "/sugestao-de-compra";

export default function PurchaseSuggestionPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a sugestão de compra...</p>}>
        <Content searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function Content({ searchParams }: { searchParams: Search }) {
  const user = await requireUser(PATH);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a sugestão de compra...</p>}>
      <Data searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function Data({ searchParams, user }: { searchParams: Search; user: CurrentUser }) {
  const header = (
    <div className={styles.header}>
      <h1>Sugestão de compra</h1>
    </div>
  );
  if (!can(user, "purchases.suggest")) {
    return (
      <>
        {header}
        <section className={styles.card}>
          <p>Você não tem permissão para ver a sugestão de compra.</p>
        </section>
      </>
    );
  }
  const { filial } = await searchParams;
  const options = await apiFetch<SuggestionOptions>("/admin/purchase-suggestion/options", { timeoutMs: 30_000 });
  if (!options.ok) redirectIfNeeded(options.error, PATH);
  // O dia de hoje é o da visita, nunca o de quando a página foi montada.
  await connection();
  const today = new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());

  return (
    <>
      {header}
      {options.ok ? <PurchaseSuggestion key={filial} options={options.data} branchId={filial} today={today} userId={user.userId} /> : <ErrorNotice error={options.error} />}
    </>
  );
}
