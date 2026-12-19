import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { SessionTable, type SessionRow } from "./list";

export const metadata: Metadata = { title: "Caixas · Suri" };


const STATUS = { todos: "all", abertos: "open", fechados: "closed" } as const;
type StatusKey = keyof typeof STATUS;
type SearchParams = Promise<{ de?: string; ate?: string; filial?: string; situacao?: string }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const today = () => new Date().toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });

export default function CashSessionsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os caixas...</p>}>
        <CashSessionsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function CashSessionsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/caixas");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os caixas...</p>}>
      <CashSessionsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function CashSessionsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "sales.view")) {
    return (
      <>
        <h1>Caixas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os caixas.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : today();
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : from;
  const branch = typeof params.filial === "string" ? params.filial : "";
  const statusKey: StatusKey = params.situacao && params.situacao in STATUS ? (params.situacao as StatusKey) : "todos";
  const query = new URLSearchParams({ from, to, status: STATUS[statusKey], ...(branch ? { branch } : {}) });
  const [sessions, branches] = await Promise.all([
    apiFetch<SessionRow[]>(`/admin/cash-sessions?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!sessions.ok) redirectIfNeeded(sessions.error, "/caixas");
  const rows = sessions.ok ? sessions.data : [];

  return (
    <>
      <h1>Caixas</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Turnos de caixa pela hora da abertura, com as sangrias, os suprimentos e a conferência do fechamento. O
          operador fecha sem ver o esperado; a diferença aparece só aqui.
        </p>
        <form action="/caixas" className={styles.inline}>
          <label>
            De
            <input type="date" name="de" defaultValue={from} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={to} />
          </label>
          <label>
            Filial
            <select name="filial" defaultValue={branch}>
              <option value="">Todas</option>
              {(branches.ok ? branches.data : []).map((item) => (
                <option key={item.id} value={item.id}>
                  {item.name}
                </option>
              ))}
            </select>
          </label>
          <label>
            Situação
            <select name="situacao" defaultValue={statusKey}>
              <option value="todos">Todos</option>
              <option value="abertos">Abertos</option>
              <option value="fechados">Fechados</option>
            </select>
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!sessions.ok && <ErrorNotice error={sessions.error} />}
        {sessions.ok && rows.length === 0 && <p className={styles.hint}>Nenhum turno no período.</p>}
        {rows.length > 0 && (
          <SessionTable rows={rows} userId={user.userId} resetKey={query.toString()} />
        )}
        {sessions.ok && sessions.data.length >= 500 && (
          <p className={styles.warning}>A lista mostra os 500 turnos mais recentes do período. Diminua o período para ver todos.</p>
        )}
      </section>
    </>
  );
}
