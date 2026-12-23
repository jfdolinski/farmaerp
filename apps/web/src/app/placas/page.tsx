import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { CardBoard } from "./list";
import { CheckForm, NewCardsForm, type QuoteCard } from "./ui";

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
        Lance aqui as plaquinhas que a loja tem, para controlar quantas estão disponíveis, em uso ou perdidas. O balconista entrega a
        plaquinha ao cliente com o <Link href="/orcamentos">orçamento</Link>, e ela volta quando o caixa conclui a venda. Se o orçamento
        vence sem virar venda, ela aparece em Não voltaram.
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
          <h2>Lançar plaquinhas</h2>
          <NewCardsForm key={branch.id} branchId={branch.id} />
        </section>
      )}
      {cards && !cards.ok && <ErrorNotice error={cards.error} />}
      {cards?.ok && cards.data.length === 0 && (
        <section className={styles.card}>
          <p>
            Nenhuma plaquinha lançada nesta filial. Até lançar a primeira, o PDV aceita qualquer número de 1 a 9999; depois, só as lançadas.
            Lance todas de uma vez.
          </p>
        </section>
      )}
      {branch && cards?.ok && cards.data.length > 0 && (
        <CardBoard key={branch.id} rows={cards.data} userId={user.userId}>
          <CheckForm branchId={branch.id} />
        </CardBoard>
      )}
    </>
  );
}
