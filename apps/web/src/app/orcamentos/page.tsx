import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { QUOTE_FILTERS, type QuoteFilter } from "./labels";
import { QuoteTable, type QuoteRow } from "./list";

export const metadata: Metadata = { title: "Orçamentos · Suri" };


type SearchParams = Promise<{ de?: string; ate?: string; filial?: string; situacao?: string }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const today = () => new Date().toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });

export default function QuotesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os orçamentos...</p>}>
        <QuotesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function QuotesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/orcamentos");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os orçamentos...</p>}>
      <QuotesData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function QuotesData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "sales.view")) {
    return (
      <>
        <h1>Orçamentos</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os orçamentos.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : today();
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : from;
  const branch = typeof params.filial === "string" ? params.filial : "";
  const filter: QuoteFilter = params.situacao && params.situacao in QUOTE_FILTERS ? (params.situacao as QuoteFilter) : "todos";
  const query = new URLSearchParams({ from, to, status: QUOTE_FILTERS[filter], ...(branch ? { branch } : {}) });
  const [quotes, branches] = await Promise.all([
    apiFetch<QuoteRow[]>(`/admin/quotes?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!quotes.ok) redirectIfNeeded(quotes.error, "/orcamentos");
  const rows = quotes.ok ? quotes.data : [];
  // Conversão: só faz sentido olhando todos os orçamentos do período.
  const converted = rows.filter((row) => row.status === "converted").length;
  const finished = rows.filter((row) => row.status !== "open").length;

  return (
    <>
      <h1>Orçamentos</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Orçamentos feitos nos terminais de orçamento, pela hora em que foram feitos. A plaquinha fica com um orçamento
          aberto por loja: usada de novo, o anterior fica substituído. O aberto que passa da validade fica vencido.
        </p>
        <form action="/orcamentos" className={styles.inline}>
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
            <select name="situacao" defaultValue={filter}>
              <option value="todos">Todas</option>
              <option value="abertos">Abertos</option>
              <option value="convertidos">Viraram venda</option>
              <option value="substituidos">Substituídos</option>
              <option value="vencidos">Vencidos</option>
            </select>
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!quotes.ok && <ErrorNotice error={quotes.error} />}
        {quotes.ok && rows.length === 0 && <p className={styles.hint}>Nenhum orçamento no período.</p>}
        {filter === "todos" && finished > 0 && (
          <p>
            Conversão: <strong>{Math.round((converted / finished) * 100)}%</strong> dos orçamentos encerrados viraram venda (
            {converted} de {finished}).
          </p>
        )}
        {rows.length > 0 && (
          <QuoteTable rows={rows} userId={user.userId} resetKey={query.toString()} />
        )}
        {quotes.ok && quotes.data.length >= 500 && (
          <p className={styles.warning}>A lista mostra os 500 orçamentos mais recentes do período. Diminua o período para ver todos.</p>
        )}
      </section>
    </>
  );
}
