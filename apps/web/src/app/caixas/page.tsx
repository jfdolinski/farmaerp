import type { Metadata } from "next";
import Link from "next/link";
import { connection } from "next/server";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { activeTab, TabItem, Tabs } from "../shell/tabs";
import styles from "../terminais/page.module.css";
import { dateTimeText } from "../vendas/labels";
import { alertText, type CashAlert } from "./alerts";
import cash from "./caixas.module.css";
import { type PaymentForm, SessionDetails } from "./details";
import { type CountRow, InformedValues } from "./informed";
import { DRAWER_METHODS, type Entry, type HistoryEvent, SITUATION_TEXT, situationOf, type Totals } from "./labels";
import { SessionTable, type SessionRow } from "./list";

export const metadata: Metadata = { title: "Fechamento de caixa · Suri" };

const STATUS = { abertos: "open", conferencia: "review", fechados: "closed", todos: "all" } as const;
type StatusKey = keyof typeof STATUS;
type SearchParams = Promise<{ de?: string; ate?: string; filial?: string; situacao?: string; caixa?: string; aba?: string | string[] }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
/** O dia em São Paulo, [back] dias atrás. */
const day = (back = 0) => new Date(Date.now() - back * 86_400_000).toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });
const dayBefore = (value: string) => new Date(Date.parse(`${value}T12:00:00Z`) - 86_400_000).toISOString().slice(0, 10);

interface SessionDetail {
  id: string;
  branch_name: string;
  terminal_name: string;
  status: "open" | "closed";
  opened_by_name: string;
  opened_at: string;
  closed_by_name: string | null;
  closed_at: string | null;
  closing_note: string | null;
  reviewed_at: string | null;
  reviewed_by_name: string | null;
  can_review: boolean;
  totals: Totals;
  outside_forms: string[];
  outside_methods: string[];
  counts: CountRow[];
  entries: Entry[];
  alerts: CashAlert[];
  history: HistoryEvent[];
}

export default function CashClosingPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os caixas...</p>}>
        <CashClosingContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function CashClosingContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/caixas");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os caixas...</p>}>
      <CashClosingData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function CashClosingData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "sales.view")) {
    return (
      <>
        <h1>Fechamento de caixa</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os caixas.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  // As datas do filtro partem de hoje: a tela é sempre montada na hora.
  await connection();
  const filters = {
    situacao: (typeof params.situacao === "string" && params.situacao in STATUS ? params.situacao : "abertos") as StatusKey,
    de: typeof params.de === "string" && DAY.test(params.de) ? params.de : day(30),
    ate: typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : day(),
    filial: typeof params.filial === "string" && UUID.test(params.filial) ? params.filial : "",
  };
  const session = typeof params.caixa === "string" && UUID.test(params.caixa) ? params.caixa : "";
  const tabs: TabItem[] = [
    { id: "caixas", label: "Caixas" },
    { id: "informados", label: "Valores informados" },
    { id: "detalhes", label: "Detalhes" },
  ];
  const tab = activeTab(tabs, params.aba);
  const keep = { ...filters, ...(session ? { caixa: session } : {}) };
  return (
    <>
      <h1>Fechamento de caixa</h1>
      <Tabs base="/caixas" items={tabs} active={tab} keep={keep}>
        {tab === "caixas" ? <SessionsTab filters={filters} selected={session} user={user} /> : <SessionTab id={session} tab={tab} user={user} />}
      </Tabs>
    </>
  );
}

async function SessionsTab({ filters, selected, user }: { filters: { situacao: StatusKey; de: string; ate: string; filial: string }; selected: string; user: CurrentUser }) {
  const status = STATUS[filters.situacao];
  const branch: Record<string, string> = filters.filial ? { branch: filters.filial } : {};
  const query = new URLSearchParams({ from: filters.de, to: filters.ate, status, ...branch });
  const older = new URLSearchParams({ to: dayBefore(filters.de), status: "open", ...branch });
  const [sessions, branches, forgotten] = await Promise.all([
    apiFetch<SessionRow[]>(`/admin/cash-sessions?${query}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
    // Caixa aberto antes do período do filtro: não some da vista.
    status === "open" ? apiFetch<SessionRow[]>(`/admin/cash-sessions?${older}`) : null,
  ]);
  if (!sessions.ok) redirectIfNeeded(sessions.error, "/caixas");
  const old = forgotten?.ok ? forgotten.data : [];
  const oldest = old.at(-1);
  return (
    <div className={cash.panel}>
      <form action="/caixas" className={styles.inline}>
        <label>
          Situação
          <select name="situacao" defaultValue={filters.situacao}>
            <option value="abertos">Abertos</option>
            <option value="conferencia">Em conferência</option>
            <option value="fechados">Fechados</option>
            <option value="todos">Todos</option>
          </select>
        </label>
        <label>
          Abertos de
          <input type="date" name="de" defaultValue={filters.de} />
        </label>
        <label>
          Até
          <input type="date" name="ate" defaultValue={filters.ate} />
        </label>
        <label>
          Filial
          <select name="filial" defaultValue={filters.filial}>
            <option value="">Todas</option>
            {(branches.ok ? branches.data : []).map((item) => (
              <option key={item.id} value={item.id}>
                {item.name}
              </option>
            ))}
          </select>
        </label>
        <button type="submit">Filtrar</button>
      </form>
      <p className={styles.hint}>
        Clique num caixa para ver os detalhes. O total de cada forma já desconta sangrias, trocos e devoluções, e o dinheiro inclui o fundo de troco. O
        caixa fechado no PDV fica em conferência até alguém concluir.
      </p>
      {oldest && (
        <p className={styles.warning}>
          {old.length === 1 ? "Há 1 caixa aberto antes deste período." : `Há ${old.length} caixas abertos antes deste período.`}{" "}
          <Link href={`/caixas?${new URLSearchParams({ ...filters, de: new Date(oldest.opened_at).toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" }) })}`}>
            Mostrar
          </Link>
        </p>
      )}
      {!sessions.ok ? (
        <ErrorNotice error={sessions.error} />
      ) : (
        <SessionTable rows={sessions.data} userId={user.userId} query={new URLSearchParams(filters).toString()} selected={selected || undefined} />
      )}
      {sessions.ok && sessions.data.length >= 500 && (
        <p className={styles.warning}>A lista mostra os 500 caixas mais recentes do período. Diminua o período para ver todos.</p>
      )}
    </div>
  );
}

async function SessionTab({ id, tab, user }: { id: string; tab: string; user: CurrentUser }) {
  if (!id) return <p className={styles.hint}>Escolha um caixa na aba Caixas para ver {tab === "detalhes" ? "os detalhes" : "os valores informados"}.</p>;
  const [result, forms] = await Promise.all([
    apiFetch<SessionDetail>(`/admin/cash-sessions/${encodeURIComponent(id)}`),
    tab === "detalhes" ? apiFetch<PaymentForm[]>("/admin/payment-forms") : null,
  ]);
  if (!result.ok) {
    redirectIfNeeded(result.error, "/caixas");
    return <ErrorNotice error={result.error} />;
  }
  const session = result.data;
  const situation = situationOf(session);
  return (
    <div className={cash.panel}>
      <p>
        <strong>
          {session.terminal_name} · {session.branch_name}
        </strong>{" "}
        · {SITUATION_TEXT[situation]} · aberto em {dateTimeText(session.opened_at)} por {session.opened_by_name}
        {session.closed_at && ` · fechado em ${dateTimeText(session.closed_at)} por ${session.closed_by_name}`}
        {session.reviewed_by_name && ` · conferido em ${dateTimeText(session.reviewed_at!)} por ${session.reviewed_by_name}`}
      </p>
      {tab === "informados" ? (
        <InformedValues
          key={session.id}
          sessionId={session.id}
          counts={session.counts}
          situation={situation}
          canReview={session.can_review}
          alerts={session.alerts.map(alertText)}
          history={session.history}
          closingNote={session.closing_note}
        />
      ) : (
        <SessionDetails
          key={session.id}
          sessionId={session.id}
          entries={session.entries}
          totals={session.totals}
          forms={forms?.ok ? forms.data.filter((form) => DRAWER_METHODS.includes(form.kind) && !session.outside_methods.includes(form.kind) && !session.outside_forms.includes(form.id)) : []}
          outsideMethods={session.outside_methods}
          editable={session.can_review && situation !== "closed"}
          userId={user.userId}
        />
      )}
    </div>
  );
}
