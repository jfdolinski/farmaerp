import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import type { Suggestion } from "./logic";
import { SuggestionList } from "./ui";
import styles from "../terminais/page.module.css";

export const metadata: Metadata = { title: "Sugestão de compra · Suri" };

type Search = Promise<{ filial?: string; fornecedor?: string; q?: string }>;
const PATH = "/sugestao-de-compra";

export default function PurchaseSuggestionPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a sugestão de compra...</p>}>
        <Content searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function Content({ searchParams }: { searchParams: Search }) {
  const user = await requireUser(PATH);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a sugestão de compra...</p>}>
      <Data searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function Data({ searchParams, user }: { searchParams: Search; user: CurrentUser }) {
  const header = (
    <div className={styles.header}>
      <h1>Sugestão de compra</h1>
    </div>
  );
  if (!can(user, "purchases.suggest")) {
    return (
      <>
        {header}
        <section className={styles.card}>
          <p>Você não tem permissão para ver a sugestão de compra.</p>
        </section>
      </>
    );
  }
  const { filial, fornecedor, q } = await searchParams;
  const branches = await apiFetch<{ id: string; name: string }[]>("/admin/branches");
  if (!branches.ok) redirectIfNeeded(branches.error, PATH);
  const branchList = branches.ok ? branches.data : [];
  const selected = branchList.find((row) => row.id === filial) ?? branchList[0];
  const search = (q ?? "").trim().slice(0, 100);
  const supplier = fornecedor && /^(none|[0-9a-f-]{36})$/i.test(fornecedor) ? fornecedor : "";
  const params = new URLSearchParams();
  if (selected) params.set("branch", selected.id);
  if (supplier) params.set("supplier", supplier);
  if (search) params.set("q", search);
  const suggestion = selected ? await apiFetch<Suggestion>(`/admin/purchase-suggestion?${params.toString()}`) : null;
  if (suggestion && !suggestion.ok) redirectIfNeeded(suggestion.error, PATH);

  return (
    <>
      {header}
      <p className={styles.hint}>
        Produtos com estoque no mínimo ou abaixo dele, com a quantidade para chegar ao máximo. Usa o mínimo e o máximo gravados
        em <Link href="/produtos/curva-abc/calculadora?aba=minmax">Calculadora de estoque</Link>. Confira, ajuste e exporte a
        planilha ou grave o <Link href={selected ? `/pedidos-de-compra?filial=${selected.id}` : "/pedidos-de-compra"}>pedido de compra</Link> de
        cada fornecedor. Pedido enviado e nota em conferência contam como mercadoria a caminho.
      </p>
      {!branches.ok && <ErrorNotice error={branches.error} />}
      {selected && (
        <form action={PATH} className={styles.inline}>
          {branchList.length > 1 && (
            <label>
              Filial
              <select name="filial" defaultValue={selected.id}>
                {branchList.map((row) => (
                  <option key={row.id} value={row.id}>
                    {row.name}
                  </option>
                ))}
              </select>
            </label>
          )}
          <label>
            Fornecedor
            <select name="fornecedor" defaultValue={supplier}>
              <option value="">Todos</option>
              {suggestion?.ok &&
                suggestion.data.suppliers.map((row) => (
                  <option key={row.id} value={row.id}>
                    {row.name} ({row.products})
                  </option>
                ))}
              <option value="none">Sem fornecedor{suggestion?.ok ? ` (${suggestion.data.withoutSupplier})` : ""}</option>
            </select>
          </label>
          <label>
            Buscar produto
            <input name="q" maxLength={100} defaultValue={search} placeholder="Nome, código ou código de barras" />
          </label>
          <button type="submit">Ver</button>
        </form>
      )}
      {suggestion && !suggestion.ok && <ErrorNotice error={suggestion.error} />}
      {selected && suggestion?.ok && (
        <SuggestionList
          key={`${selected.id}:${supplier}:${search}`}
          suggestion={suggestion.data}
          branchId={selected.id}
          branchName={selected.name}
          canOrder={can(user, "purchases.order")}
        />
      )}
    </>
  );
}
