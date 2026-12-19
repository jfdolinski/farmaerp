import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { kindLabel, MERGE_KINDS, type MergeOption } from "./kinds";
import { MergeHistoryTable, type MergeHistory } from "./history";
import { MergeForm } from "./ui";

export const metadata: Metadata = { title: "Mesclar cadastros · Suri" };

type Search = Promise<{ tipo?: string }>;

export default function MergePage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os cadastros...</p>}>
        <MergeContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function MergeContent({ searchParams }: { searchParams: Search }) {
  const user = await requireUser("/mesclar");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os cadastros...</p>}>
      <MergeData user={user} search={await searchParams} />
    </Shell>
  );
}

async function MergeData({ user, search }: { user: CurrentUser; search: { tipo?: string } }) {
  if (!can(user, "products.merge")) {
    return (
      <>
        <h1>Mesclar cadastros</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para mesclar cadastros.</p>
        </section>
      </>
    );
  }
  const kind = MERGE_KINDS.find((k) => k.value === search.tipo)?.value ?? "department";
  const [options, history] = await Promise.all([
    apiFetch<MergeOption[]>(`/admin/registry-merge/options?tipo=${kind}`),
    apiFetch<MergeHistory[]>("/admin/registry-merge/history"),
  ]);
  if (!options.ok) redirectIfNeeded(options.error, "/mesclar");
  return (
    <>
      <h1>Mesclar cadastros</h1>
      <p className={styles.hint}>
        Junte cadastros repetidos num só: marque o que fica e os que vão ser juntados a ele. Produtos, clientes, regras de preço e
        descontos passam para o que fica, e os outros são excluídos. Nas categorias, as filhas vão junto. Fabricantes do Catálogo são
        de todos os clientes e não se mesclam aqui; só os fabricantes próprios.
      </p>
      <form className={styles.inline} method="get">
        <label>
          Tipo
          <select name="tipo" defaultValue={kind}>
            {MERGE_KINDS.map((k) => (
              <option key={k.value} value={k.value}>
                {k.label}
              </option>
            ))}
          </select>
        </label>
        <button type="submit">Ver</button>
      </form>
      {!options.ok && <ErrorNotice error={options.error} />}
      {options.ok && (
        <section className={styles.card}>
          <h2>{kindLabel(kind)}</h2>
          {options.data.length < 2 ? (
            <p>Há menos de dois cadastros deste tipo; não há o que mesclar.</p>
          ) : (
            // Depois de mesclar, a lista muda e a escolha recomeça do zero.
            <MergeForm key={`${kind}-${history.ok ? (history.data[0]?.id ?? "") : ""}`} kind={kind} options={options.data} />
          )}
        </section>
      )}
      {history.ok && history.data.length > 0 && (
        <section className={styles.card}>
          <h2>Últimas mesclagens</h2>
          <MergeHistoryTable rows={history.data} userId={user.userId} />
        </section>
      )}
    </>
  );
}
