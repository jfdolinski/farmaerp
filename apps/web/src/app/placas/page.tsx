import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { CardActions, NewCardsForm, type QuoteCard } from "./ui";

export const metadata: Metadata = { title: "Plaquinhas · Suri" };

type Search = Promise<{ filial?: string }>;

export default function QuoteCardsPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as plaquinhas...</p>}>
        <QuoteCardsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function QuoteCardsContent({ searchParams }: { searchParams: Search }) {
  const user = await requireUser("/placas");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as plaquinhas...</p>}>
      <QuoteCardsData user={user} search={await searchParams} />
    </Shell>
  );
}

async function QuoteCardsData({ user, search }: { user: CurrentUser; search: { filial?: string } }) {
  if (!can(user, "sales.quote_cards")) {
    return (
      <>
        <h1>Plaquinhas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para cadastrar as plaquinhas do orçamento.</p>
        </section>
      </>
    );
  }
  const branches = await apiFetch<{ id: string; name: string }[]>("/admin/branches");
  if (!branches.ok) redirectIfNeeded(branches.error, "/placas");
  const list = branches.ok ? branches.data : [];
  const branch = list.find((b) => b.id === search.filial) ?? list[0];
  const cards = branch ? await apiFetch<QuoteCard[]>(`/admin/quote-cards?filial=${encodeURIComponent(branch.id)}`) : null;
  if (cards && !cards.ok) redirectIfNeeded(cards.error, "/placas");
  return (
    <>
      <h1>Plaquinhas</h1>
      <p className={styles.hint}>
        Cartões numerados que o balconista entrega ao cliente com o <Link href="/orcamentos">orçamento</Link>; no caixa, o número puxa o
        orçamento. Com alguma plaquinha cadastrada, o PDV da loja só aceita as ligadas. Uma plaquinha fica presa a um orçamento aberto
        até a venda ser concluída.
      </p>
      {!branches.ok && <ErrorNotice error={branches.error} />}
      {list.length > 1 && (
        <form className={styles.inline} method="get">
          <label>
            Filial
            <select name="filial" defaultValue={branch?.id}>
              {list.map((b) => (
                <option key={b.id} value={b.id}>
                  {b.name}
                </option>
              ))}
            </select>
          </label>
          <button type="submit">Ver</button>
        </form>
      )}
      {branch && (
        <section className={styles.card}>
          <NewCardsForm key={branch.id} branchId={branch.id} />
        </section>
      )}
      {cards && !cards.ok && <ErrorNotice error={cards.error} />}
      {cards?.ok && (
        <section className={styles.card}>
          {cards.data.length === 0 ? (
            <p>Nenhuma plaquinha cadastrada nesta filial. O PDV aceita qualquer número de 1 a 9999 até a primeira ser cadastrada.</p>
          ) : (
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Plaquinha</th>
                    <th>Nome</th>
                    <th>Situação</th>
                    <th>Orçamento aberto</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  {cards.data.map((card) => (
                    <tr key={card.id}>
                      <td>{card.number}</td>
                      <td>{card.label ?? "—"}</td>
                      <td>
                        <span className={`${styles.badge} ${card.active ? styles.active : styles.revoked}`}>
                          {card.active ? "Ligada" : "Desligada"}
                        </span>
                      </td>
                      <td>{card.open_quote ? `${card.open_quote.code} · ${card.open_quote.seller_name}` : "Livre"}</td>
                      <td>
                        <CardActions card={card} />
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>
      )}
    </>
  );
}
