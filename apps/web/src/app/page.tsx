import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser } from "@/lib/api";
import { AppHeader } from "./app-header";
import { ErrorNotice } from "./error-notice";
import { DashboardView } from "./painel/dashboard-view";
import { addDays, todayInBrazil } from "./painel/format";
import { Dashboard, FILTERS } from "./painel/types";
import styles from "./terminais/page.module.css";

export const metadata: Metadata = { title: "Painel · FarmaERP" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

const DAY = /^\d{4}-\d{2}-\d{2}$/;

/**
 * Página inicial: o painel de vendas e compras (quem não vê nenhum dos dois segue para os terminais,
 * como antes). Os filtros ficam no endereço, para dar para mandar o link.
 */
export default function Home({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando o painel...</p>}>
        <HomeContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function HomeContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/");
  if (!can(user, "sales.view") && !can(user, "purchases.view")) redirect("/terminais");
  const raw = await searchParams;
  const params: Record<string, string> = {};
  for (const [key, value] of Object.entries(raw)) {
    if (typeof value === "string" && value !== "") params[key] = value;
  }
  const today = todayInBrazil();
  const from = params.de && DAY.test(params.de) ? params.de : addDays(today, -29);
  const to = params.ate && DAY.test(params.ate) ? params.ate : today;
  const query = new URLSearchParams({ from, to });
  for (const [param, api] of FILTERS) {
    if (params[param]) query.set(api, params[param]);
  }
  if (params.um === "1") query.set("single", "1");
  const result = await apiFetch<Dashboard>(`/admin/dashboard?${query.toString()}`, { timeoutMs: 30_000 });
  if (!result.ok) redirectIfNeeded(result.error, "/");

  return (
    <>
      <AppHeader user={user} />
      <h1>Painel</h1>
      {!result.ok && <ErrorNotice error={result.error} />}
      {result.ok && <DashboardView data={result.data} params={params} today={today} />}
    </>
  );
}
