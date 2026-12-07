import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, catalogError, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import type { QueueItem } from "./support-logic";
import { SupportDesk } from "./ui";
import styles from "../../terminais/page.module.css";

export const metadata: Metadata = { title: "Suporte · Suri" };

export default function SupportPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando o suporte...</p>}>
        <SupportContent />
      </Suspense>
    </main>
  );
}

async function SupportContent() {
  const user = await requireUser("/plataforma/suporte");
  // O menu aparece assim que o usuário é conhecido; a fila chega em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando o suporte...</p>}>
      <SupportData user={user} />
    </Shell>
  );
}

async function SupportData({ user }: { user: CurrentUser }) {
  if (!user.platformAdmin) {
    return (
      <>
        <h1>Suporte</h1>
        <section className={styles.card}>
          <p>Esta área é só do administrador da plataforma.</p>
        </section>
      </>
    );
  }
  const queue = await apiFetch<QueueItem[]>("/platform/support/queue");
  if (!queue.ok) redirectIfNeeded(queue.error, "/plataforma/suporte");

  return (
    <>
      <div className={styles.header}>
        <h1>Suporte</h1>
        <Link href="/plataforma">Voltar para a plataforma</Link>
      </div>
      <SupportDesk
        initialQueue={queue}
        now={new Date().getTime()}
        // Erros que a tela mostra sem passar pela API (conexão, sessão e as conferências feitas antes de enviar).
        errors={{
          FA001: catalogError("FA001"),
          FA402: catalogError("FA402"),
          FA593: catalogError("FA593"),
          FA594: catalogError("FA594"),
          FA595: catalogError("FA595"),
          FA239: catalogError("FA239"),
          FA251: catalogError("FA251"),
          FA252: catalogError("FA252"),
        }}
      />
    </>
  );
}
