import type { Metadata } from "next";
import { Suspense } from "react";
import { can, type CurrentUser, requireUser } from "@/lib/api";
import { Shell } from "../app-header";
import styles from "../terminais/page.module.css";
import { ReasonsPanel } from "./panel";

export const metadata: Metadata = { title: "Motivos padrão · Suri" };

type SearchParams = Promise<{ editar?: string | string[] }>;

export default function StandardReasonsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os motivos...</p>}>
        <StandardReasonsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function StandardReasonsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/motivos-padrao");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os motivos...</p>}>
      <StandardReasonsData user={user} searchParams={searchParams} />
    </Shell>
  );
}

async function StandardReasonsData({ user, searchParams }: { user: CurrentUser; searchParams: SearchParams }) {
  const { editar } = await searchParams;
  return (
    <>
      <h1>Motivos padrão</h1>
      {can(user, "reasons.manage") ? (
        <ReasonsPanel platform={false} base="/motivos-padrao" editing={typeof editar === "string" ? editar : undefined} userId={user.userId} />
      ) : (
        <section className={styles.card}>
          <p>Você não tem permissão para cadastrar os motivos padrão.</p>
        </section>
      )}
    </>
  );
}
