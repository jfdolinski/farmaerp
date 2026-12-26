import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { activeTab, type TabItem, Tabs } from "../../shell/tabs";
import styles from "../../terminais/page.module.css";
import { type SlowBoard, timedOut } from "./labels";
import { ClientTable, RouteTable } from "./list";

export const metadata: Metadata = { title: "Consultas lentas · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

const PATH = "/plataforma/lentidao";
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
/** Dia (aaaa-mm-dd) no horário de Brasília. */
const dayOf = (value: Date) => value.toLocaleDateString("en-CA", { timeZone: "America/Sao_Paulo" });
const daysBefore = (day: string, count: number) => {
  const date = new Date(`${day}T12:00:00Z`);
  date.setUTCDate(date.getUTCDate() - count);
  return date.toISOString().slice(0, 10);
};
const dayText = (value: string) => value.split("-").reverse().join("/");
const one = (value: string | string[] | undefined) => (typeof value === "string" ? value : "");
const TABS: TabItem[] = [
  { id: "rotas", label: "Rotas" },
  { id: "clientes", label: "Clientes" },
];

export default function SlowRequestsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as consultas lentas...</p>}>
        <SlowContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function SlowContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser(PATH);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as consultas lentas...</p>}>
      <SlowData user={user} searchParams={searchParams} />
    </Shell>
  );
}

async function SlowData({ user, searchParams }: { user: CurrentUser; searchParams: SearchParams }) {
  if (!user.platformAdmin) {
    return (
      <>
        <h1>Consultas lentas</h1>
        <section className={styles.card}>
          <p>Esta área é só do administrador da plataforma.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const tab = activeTab(TABS, params.aba);
  const today = dayOf(new Date());
  const to = DAY.test(one(params.ate)) ? one(params.ate) : today;
  const from = DAY.test(one(params.de)) && one(params.de) <= to ? one(params.de) : daysBefore(to, 6);
  const wanted = UUID.test(one(params.cliente)) ? one(params.cliente) : "";
  const query = new URLSearchParams({ from, to });
  if (wanted) query.set("groupId", wanted);
  const result = await apiFetch<SlowBoard>(`/platform/slow-requests?${query}`);
  if (!result.ok) redirectIfNeeded(result.error, PATH);

  const keep: Record<string, string> = { de: from, ate: to, ...(wanted && { cliente: wanted }) };
  const period = (days: number) =>
    `${PATH}?${new URLSearchParams({ ...keep, ...(tab !== TABS[0].id && { aba: tab }), de: daysBefore(today, days - 1), ate: today })}`;
  const routesHref = `${PATH}?${new URLSearchParams({ de: from, ate: to })}`;
  const resetKey = `${from}|${to}|${wanted}`;
  const client = result.ok ? result.data.clients.find((row) => row.group_id === wanted) : undefined;
  const cut = result.ok ? timedOut(result.data.routes) : 0;

  return (
    <>
      <div className={styles.header}>
        <h1>Consultas lentas</h1>
        <Link href="/plataforma">Voltar para a plataforma</Link>
      </div>
      <Tabs base={PATH} items={TABS} active={tab} keep={keep}>
        <section className={styles.card}>
          <form method="get" className={styles.inline}>
            {tab !== TABS[0].id && <input type="hidden" name="aba" value={tab} />}
            {result.ok && (
              <label>
                Cliente
                <select name="cliente" defaultValue={wanted} key={`c${wanted}`}>
                  <option value="">Todos</option>
                  {[...result.data.clients]
                    .sort((x, y) => x.name.localeCompare(y.name, "pt-BR"))
                    .map((row) => (
                      <option key={row.group_id} value={row.group_id}>
                        {row.name}
                      </option>
                    ))}
                </select>
              </label>
            )}
            <label>
              De
              <input type="date" name="de" defaultValue={from} key={`d${from}`} />
            </label>
            <label>
              Até
              <input type="date" name="ate" defaultValue={to} key={`a${to}`} />
            </label>
            <button type="submit">Filtrar</button>
            <Link href={period(1)}>Hoje</Link>
            <Link href={period(7)}>7 dias</Link>
            <Link href={period(30)}>30 dias</Link>
          </form>
          {!result.ok && <ErrorNotice error={result.error} />}
          {result.ok && (
            <p className={styles.hint}>
              Entram as requisições da API que levaram 1 segundo ou mais, contadas por dia, cliente e rota.{" "}
              {result.data.since ? `Contagem desde ${dayText(result.data.since)}. ` : "Nenhuma requisição lenta contada ainda. "}
              Fica só o modelo da rota (com :id no lugar do registro): nunca o que foi consultado nem quem consultou. As telas que você
              abre dentro de um cliente, pela Plataforma, não entram.
            </p>
          )}
          {result.ok && cut > 0 && (
            <p className={styles.warning} role="status">
              {cut === 1 ? "1 rota passou" : `${cut.toLocaleString("pt-BR")} rotas passaram`} de 10 segundos no período: nesse ponto a
              retaguarda desiste e mostra erro para a pessoa.
            </p>
          )}
          {result.ok && tab === "rotas" && (
            <>
              <p className={styles.hint}>
                {client ? `Rotas de ${client.name}. ` : ""}
                A ordem é pelo tempo somado: o que mais pesou no período vem primeiro.
              </p>
              <RouteTable rows={result.data.routes} userId={user.userId} oneClient={wanted !== ""} resetKey={resetKey} />
            </>
          )}
          {result.ok && tab === "clientes" && (
            <>
              <p className={styles.hint}>Clique no cliente para ver as rotas dele.</p>
              <ClientTable rows={result.data.clients} userId={user.userId} routesHref={routesHref} resetKey={resetKey} />
            </>
          )}
        </section>
      </Tabs>
    </>
  );
}
