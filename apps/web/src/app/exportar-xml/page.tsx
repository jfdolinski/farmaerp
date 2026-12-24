import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, catalogError, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { AutoRefresh } from "../importacoes/ui";
import styles from "../terminais/page.module.css";
import { ExportForm } from "./form";
import { type ExportList, RUNNING } from "./labels";
import { ExportTable } from "./list";

export const metadata: Metadata = { title: "Exportar XML · Suri" };

export default function ExportXmlPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando exportações...</p>}>
        <ExportContent />
      </Suspense>
    </main>
  );
}

async function ExportContent() {
  const user = await requireUser("/exportar-xml");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando exportações...</p>}>
      <ExportData user={user} />
    </Shell>
  );
}

async function ExportData({ user }: { user: CurrentUser }) {
  if (!can(user, "fiscal.xml_export")) {
    return (
      <>
        <h1>Exportar XML</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para exportar os XML das notas.</p>
        </section>
      </>
    );
  }
  const result = await apiFetch<ExportList>("/admin/fiscal/xml-exports");
  if (!result.ok) redirectIfNeeded(result.error, "/exportar-xml");
  const data = result.ok ? result.data : null;
  const rows = data?.exports ?? [];
  // A tela se atualiza sozinha enquanto algum arquivo está sendo montado.
  const running = rows.some((row) => RUNNING.has(row.status));
  const mine = rows.some((row) => RUNNING.has(row.status) && row.mine);
  const failure = Object.fromEntries(["FA422", "FA423"].map((code) => [code, catalogError(code).message]));

  return (
    <>
      {running && <AutoRefresh />}
      <h1>Exportar XML</h1>
      <p className={styles.hint}>
        Gera um arquivo compactado (.zip) com os XML guardados no Suri, para o contador: notas emitidas e os eventos delas,
        notas recebidas e o que veio do sistema anterior. Dentro do arquivo há uma pasta por filial (pelo CNPJ) e um
        resumo.csv com a lista dos documentos. Notas rejeitadas e de homologação não entram. O arquivo é montado em
        segundo plano e fica disponível por 7 dias.
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {data && (
        <section className={styles.card}>
          <h2>Nova exportação</h2>
          <ExportForm companies={data.companies} today={data.today} busy={mine} />
        </section>
      )}
      <section className={styles.card}>
        <h2>Exportações</h2>
        {rows.length === 0 && result.ok && <p className={styles.hint}>Nenhuma exportação pedida ainda.</p>}
        {rows.length > 0 && <ExportTable rows={rows} userId={user.userId} failure={failure} />}
      </section>
    </>
  );
}
