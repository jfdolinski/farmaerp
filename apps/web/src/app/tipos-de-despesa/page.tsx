import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import type { ExpenseOptions } from "../despesas/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { NewTypeForm, TypeActions } from "./ui";

export const metadata: Metadata = { title: "Tipos de despesa · Suri" };

export default function ExpenseTypesPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os tipos de despesa...</p>}>
        <ExpenseTypesContent />
      </Suspense>
    </main>
  );
}

async function ExpenseTypesContent() {
  const user = await requireUser("/tipos-de-despesa");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os tipos de despesa...</p>}>
      <ExpenseTypesData user={user} />
    </Shell>
  );
}

async function ExpenseTypesData({ user }: { user: CurrentUser }) {
  if (!can(user, "expenses.configure")) {
    return (
      <>
        <h1>Tipos de despesa</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para configurar os tipos de despesa.</p>
        </section>
      </>
    );
  }
  const options = await apiFetch<ExpenseOptions>("/admin/expenses/options");
  if (!options.ok) redirectIfNeeded(options.error, "/tipos-de-despesa");
  return (
    <>
      <h1>Tipos de despesa</h1>
      <p className={styles.hint}>
        Os tipos classificam as <Link href="/despesas">despesas</Link> e formam o resumo do mês. Tipo desativado some do lançamento, mas
        as despesas já lançadas continuam com ele.
      </p>
      {!options.ok && <ErrorNotice error={options.error} />}
      {options.ok && (
        <>
          <section className={styles.card}>
            <NewTypeForm />
          </section>
          <section className={styles.card}>
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Tipo</th>
                    <th>Despesas lançadas</th>
                    <th>Situação</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  {options.data.types.map((type) => (
                    <tr key={type.id}>
                      <td>{type.name}</td>
                      <td>{type.expenses}</td>
                      <td>
                        <span className={`${styles.badge} ${type.is_active ? styles.active : styles.revoked}`}>
                          {type.is_active ? "Ativo" : "Desativado"}
                        </span>
                      </td>
                      <td>
                        <TypeActions type={type} />
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </section>
        </>
      )}
    </>
  );
}
