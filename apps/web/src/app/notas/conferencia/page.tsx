import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { type CheckinGroup, GroupCheckin } from "../group-checkin";

export const metadata: Metadata = { title: "Conferência em grupo · Suri" };

type Search = Promise<{ notas?: string }>;

export default function GroupCheckinPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a conferência em grupo...</p>}>
        <GroupCheckinContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function GroupCheckinContent({ searchParams }: { searchParams: Search }) {
  const { notas } = await searchParams;
  const path = `/notas/conferencia?notas=${notas ?? ""}`;
  const user = await requireUser(path);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a conferência em grupo...</p>}>
      <GroupCheckinData notas={notas ?? ""} path={path} />
    </Shell>
  );
}

async function GroupCheckinData({ notas, path }: { notas: string; path: string }) {
  const invoiceIds = [...new Set(notas.split(",").map((id) => id.trim()).filter(Boolean))];
  const group = await apiFetch<CheckinGroup>("/admin/purchase-checkin-groups/view", { method: "POST", body: { invoiceIds } });
  if (!group.ok) redirectIfNeeded(group.error, path);
  return (
    <>
      <div className={styles.header}>
        <h1>Conferência em grupo</h1>
        <Link href="/notas">Voltar para a entrada</Link>
      </div>
      <p className={styles.hint}>Várias notas do mesmo fornecedor, conferidas numa contagem só.</p>
      <section className={styles.card}>
        {group.ok ? <GroupCheckin invoiceIds={invoiceIds} group={group.data} /> : <ErrorNotice error={group.error} />}
      </section>
    </>
  );
}
