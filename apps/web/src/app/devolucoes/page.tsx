import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { brl } from "../vendas/labels";
import { DESTINATION_FILTERS, type DestinationFilter } from "./labels";
import { ReturnTable, type ReturnRow } from "./list";

export const metadata: Metadata = { title: "Devoluções · Suri" };


type SearchParams = Promise<{ de?: string; ate?: string; filial?: string; destino?: string }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const today = () => new Date().toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });

export default function ReturnsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as devoluções...</p>}>
        <ReturnsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ReturnsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/devolucoes");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as devoluções...</p>}>
      <ReturnsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ReturnsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "sales.view")) {
    return (
      <>
        <h1>Devoluções</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as devoluções.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : today();
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : from;
  const branch = typeof params.filial === "string" ? params.filial : "";
  const filter: DestinationFilter = params.destino && params.destino in DESTINATION_FILTERS ? (params.destino as DestinationFilter) : "todos";
  const query = new URLSearchParams({ from, to, destination: DESTINATION_FILTERS[filter], ...(branch ? { branch } : {}) });
  const [returns, branches] = await Promise.all([
    apiFetch<ReturnRow[]>(`/admin/returns?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!returns.ok) redirectIfNeeded(returns.error, "/devolucoes");
  const rows = returns.ok ? returns.data : [];
  const total = rows.reduce((sum, row) => sum + Number(row.total), 0);
  const waiting = rows.filter((row) => row.destination === "cash" && !row.paid).length;

  return (
    <>
      <h1>Devoluções</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Devoluções feitas nos caixas, só na loja da compra. O valor vira crédito para nova compra, abatimento na fatura do
          convênio ou dinheiro ao cliente; o dinheiro sai por uma sangria com o documento da devolução.
        </p>
        <form action="/devolucoes" className={styles.inline}>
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
            Destino
            <select name="destino" defaultValue={filter}>
              <option value="todos">Todos</option>
              <option value="credito">Crédito para nova compra</option>
              <option value="convenio">Abatimento no convênio</option>
              <option value="dinheiro">Dinheiro</option>
              <option value="crediario">Abatimento no crediário</option>
            </select>
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {filter === "convenio" && (
          <p className={styles.hint}>
            Abatimentos a fazer na próxima fatura de cada convênio. O faturamento dos convênios chega na Etapa 7.
          </p>
        )}
        {!returns.ok && <ErrorNotice error={returns.error} />}
        {returns.ok && rows.length === 0 && <p className={styles.hint}>Nenhuma devolução no período.</p>}
        {rows.length > 0 && (
          <>
            <p>
              <strong>{rows.length}</strong> {rows.length === 1 ? "devolução" : "devoluções"} · <strong>{brl(total)}</strong>
              {waiting > 0 && (
                <span className={styles.warning}>
                  {" "}
                  · {waiting === 1 ? "1 esperando a sangria" : `${waiting} esperando a sangria`}
                </span>
              )}
            </p>
            <ReturnTable rows={rows} userId={user.userId} resetKey={query.toString()} />
          </>
        )}
      </section>
    </>
  );
}
