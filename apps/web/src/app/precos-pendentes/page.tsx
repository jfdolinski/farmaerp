import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { type PriceFamilies, type PriceItemData } from "../notas/price-family";
import { PriceDecisions } from "../notas/prices";
import styles from "../terminais/page.module.css";

export const metadata: Metadata = { title: "Preços pendentes · Suri" };

const PATH = "/precos-pendentes";

interface Pending {
  can_apply: boolean;
  today: string;
  items: PriceItemData[];
  families?: PriceFamilies;
}

export default function PendingPricesPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os preços pendentes...</p>}>
        <Content />
      </Suspense>
    </main>
  );
}

async function Content() {
  const user = await requireUser(PATH);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os preços pendentes...</p>}>
      <Data user={user} />
    </Shell>
  );
}

async function Data({ user }: { user: CurrentUser }) {
  const header = (
    <div className={styles.header}>
      <h1>Preços pendentes</h1>
    </div>
  );
  if (!can(user, "purchases.view") && !can(user, "purchases.manage")) {
    return (
      <>
        {header}
        <section className={styles.card}>
          <p>Você não tem permissão para ver as entradas de mercadoria.</p>
        </section>
      </>
    );
  }
  const result = await apiFetch<Pending>("/admin/purchase-prices/pending");
  if (!result.ok) redirectIfNeeded(result.error, PATH);
  return (
    <>
      {header}
      <section className={styles.card}>
        <p className={styles.hint}>
          Produtos das notas lançadas (últimos 180 dias) cujo custo mudou e que ainda não tiveram o preço aplicado, descartado ou agendado.
          De cada produto aparece só a nota mais recente. Mudar a margem recalcula o preço, e mudar o preço recalcula a margem; preço
          fábrica e PMC vêm do Catálogo, pela UF da filial da nota.
        </p>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && result.data.items.length === 0 && <p>Nenhum preço pendente.</p>}
        {result.ok && result.data.items.length > 0 && (
          <PriceDecisions
            invoiceId={null}
            items={result.data.items}
            families={result.data.families}
            canApply={result.data.can_apply}
            today={result.data.today}
            back={PATH}
            userId={user.userId}
            showInvoice
          />
        )}
      </section>
    </>
  );
}
