import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { COMPETITOR_PERMISSION } from "../produtos/competitor-prices";
import styles from "../terminais/page.module.css";
import type { Analysis } from "./logic";
import { PriceAnalysis } from "./ui";

export const metadata: Metadata = { title: "Análise de preço · Suri" };

type Search = Promise<{ filial?: string }>;
const PATH = "/analise-de-preco";
const LOADING = <p className={styles.hint}>Carregando os produtos com estoque...</p>;

export default function PriceAnalysisPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={LOADING}>
        <Content searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function Content({ searchParams }: { searchParams: Search }) {
  const user = await requireUser(PATH);
  return (
    <Shell user={user} loading={LOADING}>
      <Data searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function Data({ searchParams, user }: { searchParams: Search; user: CurrentUser }) {
  const header = (
    <div className={styles.header}>
      <h1>Análise de preço</h1>
    </div>
  );
  if (!can(user, COMPETITOR_PERMISSION)) {
    return (
      <>
        {header}
        <section className={styles.card}>
          <p>Você não tem permissão para ver os preços da concorrência.</p>
        </section>
      </>
    );
  }
  const { filial } = await searchParams;
  const result = await apiFetch<Analysis>(`/admin/price-analysis${filial ? `?branch=${encodeURIComponent(filial)}` : ""}`, { timeoutMs: 60_000 });
  if (!result.ok) redirectIfNeeded(result.error, PATH);
  return (
    <>
      {header}
      {result.ok ? (
        <PriceAnalysis key={result.data.branch_id} analysis={result.data} userId={user.userId} canOpenProduct={can(user, "products.view")} />
      ) : (
        <ErrorNotice error={result.error} />
      )}
    </>
  );
}
