import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { AutoRefresh } from "../importacoes/ui";
import styles from "../terminais/page.module.css";
import { AccountantForm, SendNowForm } from "./form";
import { type AccountantList, OPEN } from "./labels";
import { DispatchTable } from "./list";

export const metadata: Metadata = { title: "Contador · Suri" };

export default function AccountantPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando o contador...</p>}>
        <AccountantContent />
      </Suspense>
    </main>
  );
}

async function AccountantContent() {
  const user = await requireUser("/contador");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando o contador...</p>}>
      <AccountantDataView user={user} />
    </Shell>
  );
}

async function AccountantDataView({ user }: { user: CurrentUser }) {
  if (!can(user, "accountant.manage")) {
    return (
      <>
        <h1>Contador</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para cadastrar o contador.</p>
        </section>
      </>
    );
  }
  const result = await apiFetch<AccountantList>("/admin/fiscal/accountants");
  if (!result.ok) redirectIfNeeded(result.error, "/contador");
  const data = result.ok ? result.data : null;
  const companies = data?.companies ?? [];
  // A tela se atualiza sozinha enquanto algum envio está em andamento.
  const running = companies.some((company) => company.dispatches.some((row) => OPEN.has(row.status)));
  const many = companies.length > 1;

  return (
    <>
      {running && <AutoRefresh />}
      <h1>Contador</h1>
      <p className={styles.hint}>
        Cadastre o contador de cada empresa (CNPJ) e o Suri envia a ele, por e-mail, os XML dos documentos fiscais do mês
        anterior: um arquivo compactado (.zip) por empresa, com uma pasta para cada filial. Arquivo grande vai dividido
        em partes de até 15 MB, um e-mail por parte. O e-mail sai pela conta de uma filial da empresa, configurada em
        Administração › E-mail das filiais.
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {companies.map((company) => (
        <div key={company.id} className={styles.stack}>
          {many && <h2>{company.name}</h2>}
          <section className={styles.card}>
            <h2>{many ? "Contador" : `Contador de ${company.name}`}</h2>
            <AccountantForm company={company} />
          </section>
          <section className={styles.card}>
            <h2>Enviar agora</h2>
            <p className={styles.hint}>Manda (ou manda de novo) os XML de um mês, sem esperar o dia do envio automático.</p>
            <SendNowForm company={company} today={data?.today ?? ""} />
          </section>
          <section className={styles.card}>
            <h2>Envios</h2>
            {company.dispatches.length === 0 && <p className={styles.hint}>Nenhum envio ainda.</p>}
            {company.dispatches.length > 0 && <DispatchTable rows={company.dispatches} userId={user.userId} companyId={company.id} />}
          </section>
        </div>
      ))}
    </>
  );
}
