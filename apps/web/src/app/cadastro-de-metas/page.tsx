import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { activeTab, type TabItem, Tabs } from "../shell/tabs";
import styles from "../terminais/page.module.css";
import type { GoalSheet } from "./goal-logic";
import { GoalGrid, GrowthForm } from "./ui";

export const metadata: Metadata = { title: "Cadastro de metas · Suri" };

type SearchParams = Promise<{ aba?: string; mes?: string; filial?: string }>;
const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const MONTH = /^\d{4}-(0[1-9]|1[0-2])$/;
const TABS: TabItem[] = [
  { id: "metas", label: "Metas do mês" },
  { id: "crescimento", label: "Crescimento padrão" },
];
const dayText = (day: string) => day.split("-").reverse().join("/");

export default function GoalsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando metas...</p>}>
        <GoalsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function GoalsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/cadastro-de-metas");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando metas...</p>}>
      <GoalsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function GoalsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "goals.manage")) {
    return (
      <>
        <h1>Cadastro de metas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para cadastrar metas.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const today = new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());
  const month = typeof params.mes === "string" && MONTH.test(params.mes) ? params.mes : today.slice(0, 7);
  const branch = typeof params.filial === "string" && UUID.test(params.filial) ? params.filial : "";
  const tab = activeTab(TABS, params.aba);
  const query = new URLSearchParams({ month, ...(branch ? { branch } : {}) });
  const result = await apiFetch<GoalSheet>(`/admin/goals?${query.toString()}`, { timeoutMs: 30_000 });
  if (!result.ok) redirectIfNeeded(result.error, "/cadastro-de-metas");
  const sheet = result.ok ? result.data : null;
  const keep = { mes: month, ...(branch ? { filial: branch } : {}) };
  const noGrowth = sheet !== null && Object.keys(sheet.growth.network).length === 0 && Object.keys(sheet.growth.branches).length === 0;

  return (
    <>
      <h1>Cadastro de metas</h1>
      <Tabs base="/cadastro-de-metas" items={TABS} active={tab} keep={keep}>
        <section className={styles.card}>
          {!result.ok && <ErrorNotice error={result.error} />}
          {tab === "crescimento" && sheet && <GrowthForm sheet={sheet} />}
          {tab === "metas" && (
            <>
              <p className={styles.hint}>
                As metas do mês são criadas sozinhas na madrugada do dia 1º, pelo crescimento padrão, e refeitas até o dia 3. Unidades, produto e
                fabricante ficam em <Link href="/metas">Metas</Link>.
              </p>
              <form action="/cadastro-de-metas" className={styles.inline}>
                <label>
                  Mês
                  <input type="month" name="mes" defaultValue={month} />
                </label>
                <label>
                  Filial
                  <select name="filial" defaultValue={branch}>
                    <option value="">Todas</option>
                    {(sheet?.branches ?? []).map((item) => (
                      <option key={item.branch_id} value={item.branch_id}>
                        {item.name}
                      </option>
                    ))}
                  </select>
                </label>
                <button type="submit">Filtrar</button>
              </form>
              {sheet && (
                <>
                  <p className={styles.hint}>
                    Base: vendas de {dayText(sheet.base_from)} a {dayText(sheet.base_to)}.
                    {!sheet.base_closed && " Esse período ainda não terminou: a meta calculada aparece quando ele fechar."}
                  </p>
                  {noGrowth && (
                    <p className={styles.warning}>
                      Nenhum percentual definido ainda. Preencha em{" "}
                      <Link href={`/cadastro-de-metas?${new URLSearchParams({ ...keep, aba: "crescimento" }).toString()}`}>Crescimento padrão</Link> para as
                      metas saírem sozinhas.
                    </p>
                  )}
                  <GoalGrid key={`${month}/${branch}`} sheet={sheet} branch={branch} />
                </>
              )}
            </>
          )}
        </section>
      </Tabs>
    </>
  );
}
