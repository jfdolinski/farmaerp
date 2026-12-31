import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { type FractionRow, FractionTable } from "./list";

export const metadata: Metadata = { title: "Reprocessar fracionamento · Suri" };

export default function ImportedFractionsPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Procurando notas a corrigir...</p>}>
        <ImportedFractionsContent />
      </Suspense>
    </main>
  );
}

async function ImportedFractionsContent() {
  const user = await requireUser("/notas-importadas/fracionamento");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Procurando notas a corrigir...</p>}>
      <ImportedFractionsData user={user} />
    </Shell>
  );
}

async function ImportedFractionsData({ user }: { user: CurrentUser }) {
  if (!can(user, "purchases.post")) {
    return (
      <>
        <h1>Reprocessar fracionamento</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para lançar notas de compra.</p>
        </section>
      </>
    );
  }
  const result = await apiFetch<{ total: number; rows: FractionRow[] }>("/admin/imported-notes/fractions", { timeoutMs: 60_000 });
  if (!result.ok) redirectIfNeeded(result.error, "/notas-importadas/fracionamento");

  return (
    <>
      <h1>Reprocessar fracionamento</h1>
      <p>
        <Link href="/notas-importadas">Voltar às notas importadas</Link>
      </p>
      <section className={styles.card}>
        <p className={styles.hint}>
          Produtos com notas importadas que entraram com um fracionamento diferente do que está hoje no código do fornecedor.
          Para um produto aparecer aqui, preencha o fracionamento no vínculo dele com o fornecedor (no cadastro do produto ou
          do fornecedor).
        </p>
        <p className={styles.hint}>
          Reprocessar corrige a quantidade e o custo das notas, a diferença no estoque e o custo das vendas feitas desde a
          importação. Se o saldo já foi contado ou ajustado depois da nota, ele não muda: só o custo é acertado.
        </p>
        {result.ok ? <FractionTable rows={result.data.rows} userId={user.userId} /> : <ErrorNotice error={result.error} />}
        {result.ok && result.data.total > result.data.rows.length && (
          <p className={styles.warning}>
            São {result.data.total} ao todo; a lista mostra {result.data.rows.length} por vez. Reprocesse estes para ver os próximos.
          </p>
        )}
      </section>
    </>
  );
}
