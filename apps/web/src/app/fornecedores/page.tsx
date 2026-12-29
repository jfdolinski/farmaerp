import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { SupplierTable, type SupplierListRow } from "./list";

export const metadata: Metadata = { title: "Fornecedores · Suri" };

const PAGE_LIMIT = 50;

type SearchParams = Promise<{ q?: string | string[] }>;

export default function SuppliersPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando fornecedores...</p>}>
        <SuppliersContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function SuppliersContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/fornecedores");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando fornecedores...</p>}>
      <SuppliersData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function SuppliersData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const canManage = can(user, "purchases.manage");

  if (!can(user, "purchases.view") && !canManage) {
    return (
      <>
        <h1>Fornecedores</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os fornecedores.</p>
        </section>
      </>
    );
  }

  const { q } = await searchParams;
  const query = typeof q === "string" ? q.trim() : "";
  const suppliers = await apiFetch<SupplierListRow[]>(`/admin/suppliers?q=${encodeURIComponent(query)}`);
  if (!suppliers.ok) redirectIfNeeded(suppliers.error, "/fornecedores");

  return (
    <>
      <div className={styles.header}>
        <h1>Fornecedores</h1>
        {canManage && <Link href="/fornecedores/novo">Novo fornecedor</Link>}
      </div>
      <section className={styles.card}>
        <form action="/fornecedores" className={styles.inline}>
          <label>
            Buscar
            <input
              name="q"
              type="search"
              size={40}
              maxLength={200}
              defaultValue={query}
              placeholder="Nome, CPF ou CNPJ, com ao menos 8 dígitos"
            />
          </label>
          <button type="submit">Buscar</button>
        </form>
        {!suppliers.ok && <ErrorNotice error={suppliers.error} />}
        {suppliers.ok && suppliers.data.length === 0 && (
          <p className={styles.hint}>{query ? "Nenhum fornecedor encontrado." : "Nenhum fornecedor cadastrado ainda."}</p>
        )}
        {suppliers.ok && suppliers.data.length > 0 && <SupplierTable rows={suppliers.data} userId={user.userId} resetKey={query} />}
        {suppliers.ok && suppliers.data.length === PAGE_LIMIT && (
          <p className={styles.hint}>Mostrando os {PAGE_LIMIT} primeiros. Refine a busca para encontrar outros.</p>
        )}
      </section>
    </>
  );
}
