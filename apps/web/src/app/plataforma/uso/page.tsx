import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { activeTab, type TabItem, Tabs } from "../../shell/tabs";
import styles from "../../terminais/page.module.css";
import facts from "../catalog-sync.module.css";
import { APP_NAMES, type AppCode, changeText, COUNTED_APPS, everyDay, screenRows, type UsageBoard } from "./labels";
import { BranchTable, ClientTable, DayTable, ScreenTable } from "./list";
import { SCREENS } from "./screens";

export const metadata: Metadata = { title: "Uso do sistema · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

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
  { id: "clientes", label: "Clientes" },
  { id: "telas", label: "Telas" },
  { id: "detalhe", label: "Detalhe do cliente" },
];

export default function UsagePage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando o uso do sistema...</p>}>
        <UsageContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function UsageContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/plataforma/uso");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando o uso do sistema...</p>}>
      <UsageData user={user} searchParams={searchParams} />
    </Shell>
  );
}

async function UsageData({ user, searchParams }: { user: CurrentUser; searchParams: SearchParams }) {
  if (!user.platformAdmin) {
    return (
      <>
        <h1>Uso do sistema</h1>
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
  const from = DAY.test(one(params.de)) && one(params.de) <= to ? one(params.de) : daysBefore(to, 29);
  const app = COUNTED_APPS.includes(one(params.app) as AppCode) ? (one(params.app) as AppCode) : "";
  const wanted = UUID.test(one(params.cliente)) ? one(params.cliente) : "";
  const query = new URLSearchParams({ from, to });
  if (app) query.set("app", app);
  if (tab === "detalhe" && wanted) query.set("groupId", wanted);
  const result = await apiFetch<UsageBoard>(`/platform/screen-usage?${query}`);
  if (!result.ok) redirectIfNeeded(result.error, "/plataforma/uso");

  // Os filtros valem para as três abas.
  const keep: Record<string, string> = { de: from, ate: to, ...(app && { app }), ...(wanted && { cliente: wanted }) };
  const period = (days: number) =>
    `/plataforma/uso?${new URLSearchParams({ ...keep, ...(tab !== TABS[0].id && { aba: tab }), de: daysBefore(today, days - 1), ate: today })}`;
  const detailHref = `/plataforma/uso?${new URLSearchParams({ de: from, ate: to, ...(app && { app }), aba: "detalhe" })}`;
  const resetKey = `${from}|${to}|${app}|${wanted}`;

  return (
    <>
      <div className={styles.header}>
        <h1>Uso do sistema</h1>
        <Link href="/plataforma">Voltar para a plataforma</Link>
      </div>
      <Tabs base="/plataforma/uso" items={TABS} active={tab} keep={keep}>
        <section className={styles.card}>
          <form method="get" className={styles.inline}>
            {tab !== TABS[0].id && <input type="hidden" name="aba" value={tab} />}
            {tab !== "detalhe" && wanted && <input type="hidden" name="cliente" value={wanted} />}
            {tab === "detalhe" && result.ok && (
              <label>
                Cliente
                <select name="cliente" defaultValue={wanted} key={`c${wanted}`}>
                  <option value="">Escolha o cliente</option>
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
            {COUNTED_APPS.length > 1 && (
              <label>
                Aplicativo
                <select name="app" defaultValue={app} key={`p${app}`}>
                  <option value="">Todos</option>
                  {COUNTED_APPS.map((code) => (
                    <option key={code} value={code}>
                      {APP_NAMES[code]}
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
              {result.data.since
                ? `Contagem desde ${dayText(result.data.since)}. O PDV e o Suri Equipe começam a contar quando cada aparelho recebe a versão nova. `
                : "Nenhuma tela contada ainda. "}
              As telas que você abre dentro de um cliente, pela Plataforma, não entram.
            </p>
          )}
          {result.ok && <Panel tab={tab} board={result.data} user={user} app={app} wanted={wanted} detailHref={detailHref} resetKey={resetKey} />}
        </section>
      </Tabs>
    </>
  );
}

function Panel({
  tab,
  board,
  user,
  app,
  wanted,
  detailHref,
  resetKey,
}: {
  tab: string;
  board: UsageBoard;
  user: CurrentUser;
  app: AppCode | "";
  wanted: string;
  detailHref: string;
  resetKey: string;
}) {
  if (tab === "clientes") {
    return (
      <>
        <p className={styles.hint}>
          A comparação é com o período anterior do mesmo tamanho: {dayText(board.previous_from)} a {dayText(board.previous_to)}. Clique
          no cliente para ver as telas dele.
        </p>
        <ClientTable board={board} userId={user.userId} detailHref={detailHref} />
      </>
    );
  }
  const rows = screenRows(board.screens, app, SCREENS);
  if (tab === "telas") {
    const never = rows.filter((row) => row.opened === 0).length;
    return (
      <>
        <p className={styles.hint}>
          {never === 0
            ? "Todas as telas foram abertas no período."
            : `${never.toLocaleString("pt-BR")} de ${rows.length.toLocaleString("pt-BR")} telas não foram abertas por ninguém no período. Para vê-las primeiro, clique em Vezes aberta.`}
        </p>
        <ScreenTable rows={rows} userId={user.userId} resetKey={resetKey} />
      </>
    );
  }
  const client = board.clients.find((row) => row.group_id === wanted);
  if (!client) return <p>Escolha o cliente para ver as telas dele e o uso dia a dia.</p>;
  return (
    <>
      <h2>{client.name}</h2>
      <dl className={facts.facts}>
        <div>
          <dt>Telas abertas</dt>
          <dd>{client.opened.toLocaleString("pt-BR")}</dd>
          <small className={styles.hint}>{changeText(client.opened, client.previous_opened, board)}</small>
        </div>
        <div>
          <dt>Pessoas</dt>
          <dd>{client.people.toLocaleString("pt-BR")}</dd>
        </div>
        <div>
          <dt>Dias com uso</dt>
          <dd>{client.days.toLocaleString("pt-BR")}</dd>
        </div>
        <div>
          <dt>Suri Impressão (dias ligado)</dt>
          <dd>{(client.print_days ?? 0).toLocaleString("pt-BR")}</dd>
        </div>
      </dl>
      <h3>Telas</h3>
      <ScreenTable rows={rows} userId={user.userId} oneClient resetKey={resetKey} />
      <h3>PDV por filial</h3>
      <p className={styles.hint}>A retaguarda não aparece aqui: quem entra nela não escolhe uma filial.</p>
      <BranchTable rows={board.branches ?? []} userId={user.userId} resetKey={resetKey} />
      <h3>Dia a dia</h3>
      <DayTable days={everyDay(board)} userId={user.userId} resetKey={resetKey} />
    </>
  );
}
