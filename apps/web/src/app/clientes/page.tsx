import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { CustomerTable, type CustomerRow } from "./list";

export const metadata: Metadata = { title: "Clientes · Suri" };

const PAGE_LIMIT = 50;


type SearchParams = Promise<{ q?: string | string[] }>;

export default function CustomersPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando clientes...</p>}>
        <CustomersContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function CustomersContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/clientes");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando clientes...</p>}>
      <CustomersData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function CustomersData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const canManage = can(user, "customers.manage");

  if (!can(user, "customers.view") && !canManage) {
    return (
      <>
        <h1>Clientes</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os clientes.</p>
        </section>
      </>
    );
  }

  const { q } = await searchParams;
  const query = typeof q === "string" ? q.trim() : "";
  const customers = await apiFetch<CustomerRow[]>(`/admin/customers?q=${encodeURIComponent(query)}`);
  if (!customers.ok) redirectIfNeeded(customers.error, "/clientes");

  return (
    <>
      <div className={styles.header}>
        <h1>Clientes</h1>
        <div className={styles.nav}>
          <Link href="/clientes/curva-abc">Curva ABC</Link>
          {can(user, "agreements.manage") && <Link href="/convenios">Convênios</Link>}
          {canManage && <Link href="/clientes/novo">Novo cliente</Link>}
        </div>
      </div>
      <section className={styles.card}>
        <form action="/clientes" className={styles.inline}>
          <label>
            Buscar
            <input
              name="q"
              type="search"
              size={40}
              maxLength={200}
              defaultValue={query}
              placeholder="Nome, código, CPF ou CNPJ completo"
            />
          </label>
          <button type="submit">Buscar</button>
        </form>
        {!customers.ok && <ErrorNotice error={customers.error} />}
        {customers.ok && customers.data.length === 0 && (
          <p className={styles.hint}>{query ? "Nenhum cliente encontrado." : "Nenhum cliente cadastrado ainda."}</p>
        )}
        {customers.ok && customers.data.length > 0 && (
          <CustomerTable rows={customers.data} userId={user.userId} resetKey={query} />
        )}
        {customers.ok && customers.data.length === PAGE_LIMIT && (
          <p className={styles.hint}>Mostrando os {PAGE_LIMIT} primeiros. Refine a busca para encontrar outros.</p>
        )}
      </section>
    </>
  );
}
