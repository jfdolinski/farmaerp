import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { AuthEventTable, type AuthEventRow } from "./list";

export const metadata: Metadata = { title: "Entradas no PDV · Suri" };


type SearchParams = Promise<{ de?: string; ate?: string; filial?: string; marcadas?: string }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const today = () => new Date().toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });

export default function PdvAuthEventsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as entradas...</p>}>
        <PdvAuthEventsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function PdvAuthEventsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/entradas-pdv");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as entradas...</p>}>
      <PdvAuthEventsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function PdvAuthEventsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "users.view")) {
    return (
      <>
        <h1>Entradas no PDV</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as entradas no PDV.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : today();
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : from;
  const branch = typeof params.filial === "string" ? params.filial : "";
  const onlyAlerts = params.marcadas === "1";
  const query = new URLSearchParams({ from, to, alerts: onlyAlerts ? "1" : "0", ...(branch ? { branch } : {}) });
  const [events, branches] = await Promise.all([
    apiFetch<AuthEventRow[]>(`/admin/pdv-auth-events?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!events.ok) redirectIfNeeded(events.error, "/entradas-pdv");
  const rows = events.ok ? events.data : [];
  const marked = rows.filter((row) => row.alert !== null).length;

  return (
    <>
      <h1>Entradas no PDV</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Cada entrada no caixa, liberação e identificação de vendedor feita nos PDVs, com as falhas, os bloqueios por
          tentativas e as entradas liberadas pelo gerente. Chegam pela sincronização, também as feitas sem internet.
        </p>
        <form action="/entradas-pdv" className={styles.inline}>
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
            <input type="checkbox" name="marcadas" value="1" defaultChecked={onlyAlerts} /> Só as marcadas para conferir
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!events.ok && <ErrorNotice error={events.error} />}
        {events.ok && rows.length === 0 && <p className={styles.hint}>Nenhuma entrada no período.</p>}
        {rows.length > 0 && (
          <>
            <p>
              <strong>{rows.length}</strong> {rows.length === 1 ? "registro" : "registros"}
              {marked > 0 && (
                <span className={styles.warning}> · {marked === 1 ? "1 marcado para conferir" : `${marked} marcados para conferir`}</span>
              )}
              {rows.length === 500 && <span className={styles.hint}> · mostrando os 500 mais recentes; filtre o período</span>}
            </p>
            <AuthEventTable rows={rows} userId={user.userId} resetKey={query.toString()} />
          </>
        )}
      </section>
    </>
  );
}
