import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "./app-header";
import { ErrorNotice } from "./error-notice";
import { DashboardView } from "./painel/dashboard-view";
import { CounterView } from "./painel/counter-view";
import { CustomersView } from "./painel/customers-view";
import { FinanceView } from "./painel/finance-view";
import { GoalsView } from "./painel/goals-view";
import { StockView } from "./painel/stock-view";
import { activeTab, TabItem, Tabs } from "./shell/tabs";
import { addDays, comparison, todayInBrazil } from "./painel/format";
import { Calendar, CounterDashboard, CustomersDashboard, Dashboard, FILTERS, SalesAlerts, Insights, Pace, FinanceDashboard, GoalIndicators, GoalsDashboard, HoursDashboard, StockDashboard, Weather, WeatherSales } from "./painel/types";
import styles from "./terminais/page.module.css";

export const metadata: Metadata = { title: "Painel · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

const DAY = /^\d{4}-\d{2}-\d{2}$/;

/**
 * Página inicial: o painel em abas (vendas e compras; estoque). Quem não vê nenhuma segue para os
 * terminais, como antes. O período e os filtros ficam no endereço e valem para as abas.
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
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando o painel...</p>}>
      <HomeData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function HomeData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const tabs: TabItem[] = [
    ...(can(user, "sales.view") || can(user, "purchases.view") ? [{ id: "vendas", label: "Vendas e compras" }] : []),
    ...(can(user, "sales.view") || can(user, "goals.manage") ? [{ id: "metas", label: "Metas e horários" }] : []),
    ...(can(user, "sales.view") ? [{ id: "movimento", label: "Movimento da loja" }] : []),
    ...(can(user, "stock.view") ? [{ id: "estoque", label: "Estoque" }] : []),
    ...(can(user, "sales.view") && can(user, "customers.view") ? [{ id: "clientes", label: "Clientes" }] : []),
    ...(can(user, "purchases.view") || can(user, "payables.pay") || can(user, "credit.view") ? [{ id: "financeiro", label: "Financeiro" }] : []),
  ];
  if (tabs.length === 0) redirect("/terminais");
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
  // Origem: do sistema ou das notas importadas (sem o parâmetro, todas).
  const origin = ORIGINS[params.origem];
  if (origin) query.set("origin", origin);
  const tab = activeTab(tabs, params.aba);
  // As outras abas mantêm o período e os filtros.
  const keep = Object.fromEntries(Object.entries(params).filter(([key]) => key !== "aba"));

  return (
    <>
      <h1>Painel</h1>
      <Tabs base="/" items={tabs} active={tab} keep={keep}>
        {tab === "vendas" && <SalesTab query={query} params={params} today={today} />}
        {tab === "metas" && <GoalsTab query={query} params={params} today={today} />}
        {tab === "movimento" && <CounterTab query={query} params={params} today={today} />}
        {tab === "estoque" && <StockTab query={query} params={params} today={today} />}
        {tab === "clientes" && <CustomersTab query={query} params={params} today={today} />}
        {tab === "financeiro" && <FinanceTab query={query} params={params} today={today} />}
      </Tabs>
    </>
  );
}

/** ?origem= do endereço e o valor que a API usa. */
const ORIGINS: Record<string, "system" | "import" | undefined> = { sistema: "system", importadas: "import" };

async function SalesTab({ query, params, today }: { query: URLSearchParams; params: Record<string, string>; today: string }) {
  // Com o que comparar e o corte "até a mesma hora" (só esta aba usa).
  const { compare, cut } = comparison(params);
  query.set("compare", compare);
  if (cut) query.set("cut", "1");
  // Ritmo do dia e projeção: só quando o período chega até hoje.
  const paceQuery = new URLSearchParams();
  for (const key of ["branch", "seller", "origin"]) {
    const value = query.get(key);
    if (value) paceQuery.set(key, value);
  }
  // Normal esperado e recordes: os filtros do painel, sem a comparação.
  const insightsQuery = new URLSearchParams(query);
  for (const key of ["compare", "cut", "supplier"]) insightsQuery.delete(key);
  if (params.lojas === "1") query.set("same_stores", "1");
  const weatherQuery = new URLSearchParams({ from: query.get("from") ?? "", to: query.get("to") ?? "" });
  if (query.get("branch")) weatherQuery.set("branch", query.get("branch") ?? "");
  const weatherSalesQuery = new URLSearchParams();
  for (const key of ["branch", "origin"]) {
    const value = query.get(key);
    if (value) weatherSalesQuery.set(key, value);
  }
  const [result, insights, pace, calendar, alerts, weather, weatherSales] = await Promise.all([
    apiFetch<Dashboard>(`/admin/dashboard?${query.toString()}`, { timeoutMs: 30_000 }),
    apiFetch<Insights>(`/admin/dashboard/insights?${insightsQuery.toString()}`, { timeoutMs: 30_000 }),
    query.get("to") === today ? apiFetch<Pace>(`/admin/dashboard/pace?${paceQuery.toString()}`, { timeoutMs: 30_000 }) : null,
    // Calendário da farmácia (filial, vendedor e origem) e alertas de hoje.
    apiFetch<Calendar>(`/admin/dashboard/calendar?${paceQuery.toString()}`, { timeoutMs: 30_000 }),
    apiFetch<SalesAlerts>("/sales-alerts/mine"),
    // Clima do período (INMET), para ler junto das vendas por dia.
    apiFetch<Weather>(`/admin/dashboard/weather?${weatherQuery.toString()}`, { timeoutMs: 15_000 }),
    // Clima e vendas: filial e origem, por todo o histórico com clima.
    apiFetch<WeatherSales>(`/admin/dashboard/weather-sales?${weatherSalesQuery.toString()}`, { timeoutMs: 30_000 }),
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/");
  return result.ok ? (
    <DashboardView
      data={result.data}
      pace={pace?.ok ? pace.data : null}
      insights={insights.ok ? insights.data : null}
      calendar={calendar.ok ? calendar.data : null}
      alerts={alerts.ok ? alerts.data : null}
      weather={weather.ok ? weather.data : null}
      weatherSales={weatherSales.ok ? weatherSales.data : null}
      params={params}
      today={today}
    />
  ) : (
    <ErrorNotice error={result.error} />
  );
}

/** Movimento da loja (Suri Contador): só a filial vale, e sem período escolhido mostra hoje. */
async function CounterTab({ query, params, today }: { query: URLSearchParams; params: Record<string, string>; today: string }) {
  const chosen = params.de !== undefined || params.ate !== undefined;
  const counter = new URLSearchParams({ from: (chosen && query.get("from")) || today, to: (chosen && query.get("to")) || today });
  const branch = query.get("branch");
  if (branch) counter.set("branch", branch);
  const result = await apiFetch<CounterDashboard>(`/admin/dashboard/counter?${counter.toString()}`, { timeoutMs: 30_000 });
  if (!result.ok) redirectIfNeeded(result.error, "/?aba=movimento");
  return result.ok ? <CounterView data={result.data} params={params} today={today} /> : <ErrorNotice error={result.error} />;
}

/** Estoque: só filial, categoria, fabricante e produto valem. */
async function StockTab({ query, params, today }: { query: URLSearchParams; params: Record<string, string>; today: string }) {
  const stock = new URLSearchParams();
  for (const key of ["from", "to", "branch", "category", "manufacturer", "product"]) {
    const value = query.get(key);
    if (value) stock.set(key, value);
  }
  const result = await apiFetch<StockDashboard>(`/admin/dashboard/stock?${stock.toString()}`, { timeoutMs: 30_000 });
  if (!result.ok) redirectIfNeeded(result.error, "/?aba=estoque");
  return result.ok ? <StockView data={result.data} params={params} today={today} /> : <ErrorNotice error={result.error} />;
}

/** Financeiro: só a filial e o fornecedor valem. */
async function FinanceTab({ query, params, today }: { query: URLSearchParams; params: Record<string, string>; today: string }) {
  const finance = new URLSearchParams();
  for (const key of ["from", "to", "branch", "supplier"]) {
    const value = query.get(key);
    if (value) finance.set(key, value);
  }
  const result = await apiFetch<FinanceDashboard>(`/admin/dashboard/finance?${finance.toString()}`, { timeoutMs: 30_000 });
  if (!result.ok) redirectIfNeeded(result.error, "/?aba=financeiro");
  return result.ok ? <FinanceView data={result.data} params={params} today={today} /> : <ErrorNotice error={result.error} />;
}

/** Clientes: só a filial e o vendedor valem. */
async function CustomersTab({ query, params, today }: { query: URLSearchParams; params: Record<string, string>; today: string }) {
  const customers = new URLSearchParams();
  for (const key of ["from", "to", "branch", "seller", "origin"]) {
    const value = query.get(key);
    if (value) customers.set(key, value);
  }
  const result = await apiFetch<CustomersDashboard>("/admin/dashboard/customers?" + customers.toString(), { timeoutMs: 30_000 });
  if (!result.ok) redirectIfNeeded(result.error, "/?aba=clientes");
  return result.ok ? <CustomersView data={result.data} params={params} today={today} /> : <ErrorNotice error={result.error} />;
}

/** Metas do mês (?mes=aaaa-mm) e mapa de horários do período; filial e vendedor valem. */
async function GoalsTab({ query, params, today }: { query: URLSearchParams; params: Record<string, string>; today: string }) {
  const month = params.mes && /^\d{4}-(0[1-9]|1[0-2])$/.test(params.mes) ? params.mes : today.slice(0, 7);
  const filters = new URLSearchParams();
  for (const key of ["branch", "seller"]) {
    const value = query.get(key);
    if (value) filters.set(key, value);
  }
  const hoursQuery = new URLSearchParams(filters);
  const origin = query.get("origin");
  if (origin) hoursQuery.set("origin", origin);
  hoursQuery.set("from", query.get("from") ?? today);
  hoursQuery.set("to", query.get("to") ?? today);
  filters.set("month", month);
  const [goals, indicators, hours] = await Promise.all([
    apiFetch<GoalsDashboard>("/admin/dashboard/goals?" + filters.toString(), { timeoutMs: 30_000 }),
    apiFetch<GoalIndicators>("/admin/dashboard/goal-indicators?" + filters.toString(), { timeoutMs: 30_000 }),
    apiFetch<HoursDashboard>("/admin/dashboard/hours?" + hoursQuery.toString(), { timeoutMs: 30_000 }),
  ]);
  if (!goals.ok) redirectIfNeeded(goals.error, "/?aba=metas");
  if (!goals.ok) return <ErrorNotice error={goals.error} />;
  if (!indicators.ok) return <ErrorNotice error={indicators.error} />;
  if (!hours.ok) return <ErrorNotice error={hours.error} />;
  return <GoalsView goals={goals.data} indicators={indicators.data} hours={hours.data} params={params} today={today} />;
}
