import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { type DeliverySettings, DeliveryFeeForm, FlowKeyForm, type FlowKeyRow, type FlowRejection, SeparationInfo, type SeparationRow } from "./ui";

export const metadata: Metadata = { title: "Flow · Suri" };

export default function FlowPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a integração com o Flow...</p>}>
        <FlowContent />
      </Suspense>
    </main>
  );
}

async function FlowContent() {
  const user = await requireUser("/flow");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a integração com o Flow...</p>}>
      <FlowData user={user} />
    </Shell>
  );
}

async function FlowData({ user }: { user: CurrentUser }) {
  if (!can(user, "flow.manage")) {
    return (
      <>
        <h1>Flow</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para configurar a integração com o Flow.</p>
        </section>
      </>
    );
  }
  const [result, delivery] = await Promise.all([
    apiFetch<{ configured: boolean; branches: FlowKeyRow[]; rejections: FlowRejection[]; separation: SeparationRow[] }>("/admin/flow-keys"),
    apiFetch<DeliverySettings>("/admin/delivery-settings"),
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/flow");
  return (
    <>
      <h1>Flow</h1>
      <p className={styles.hint}>
        As vendas do balcão marcadas como entrega vão para o Flow, que cuida da entrega. Cada filial é uma loja no Flow, com a
        própria chave: gere a chave no Flow e cole aqui. Ela é conferida no Flow antes de ser salva. Se a venda for cancelada
        depois do envio, o Suri avisa o Flow. A situação de cada entrega aparece na venda. Os pedidos feitos no Flow
        descem como orçamento F no caixa da loja, que confere, recebe e emite a nota.
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {result.ok && !result.data.configured && (
        <p className={styles.warning}>A ligação com o Flow ainda não está ligada no servidor (falta o endereço do Flow na API).</p>
      )}
      {delivery.ok && (
        <section className={styles.card}>
          <h2>Taxa de entrega</h2>
          <DeliveryFeeForm settings={delivery.data} />
        </section>
      )}
      {result.ok && result.data.branches.length === 0 && <p className={styles.hint}>Nenhuma filial para configurar.</p>}
      {result.ok &&
        result.data.branches.map((row) => (
          <section key={row.branch_id} className={styles.card}>
            <h2>
              {row.branch_name}
              <small className={styles.hint}> · {row.company_name}</small>
            </h2>
            <FlowKeyForm row={row} rejections={result.data.rejections.filter((r) => r.branch_id === row.branch_id)} />
            {result.data.separation
              .filter((s) => s.branch_id === row.branch_id)
              .map((s) => (
                <div key={s.branch_id}>
                  <h3>Separação dos pedidos</h3>
                  <SeparationInfo row={s} />
                </div>
              ))}
          </section>
        ))}
    </>
  );
}
