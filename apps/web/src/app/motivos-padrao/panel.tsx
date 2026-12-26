import Link from "next/link";
import { apiFetch, redirectIfNeeded } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { NewEntry } from "../shell/new-entry";
import styles from "../terminais/page.module.css";
import { ReasonEditor, type ReasonRow, ReasonTable } from "./ui";

/** Cadastro de motivos: a lista e o formulário. O do cliente e o da Plataforma são a mesma tela. */
export async function ReasonsPanel({ platform, base, editing, userId }: { platform: boolean; base: string; editing?: string; userId: string }) {
  const result = await apiFetch<ReasonRow[]>(platform ? "/platform/standard-reasons" : "/admin/standard-reasons");
  if (!result.ok) {
    redirectIfNeeded(result.error, base);
    return <ErrorNotice error={result.error} />;
  }
  const row = editing ? result.data.find(({ id }) => id === editing) : undefined;
  return (
    <>
      <p className={styles.hint}>
        Os motivos que as telas oferecem quando pedem um. O marcado como padrão já vem preenchido, e sempre dá para
        escolher outro ou digitar. Cada tela tem um padrão só: marcar um tira a marca do anterior. Motivo desativado sai
        das telas; o que já foi registrado com ele não muda.
      </p>
      {row ? (
        <section className={styles.card}>
          <div className={styles.header}>
            <h2>Alterar motivo</h2>
            <Link href={base}>Fechar</Link>
          </div>
          <ReasonEditor key={row.id} row={row} platform={platform} />
        </section>
      ) : (
        <NewEntry label="Novo motivo">
          <section className={styles.card}>
            <h2>Novo motivo</h2>
            <ReasonEditor platform={platform} />
          </section>
        </NewEntry>
      )}
      <section className={styles.card}>
        <ReasonTable rows={result.data} edit={`${base}${base.includes("?") ? "&" : "?"}editar=`} userId={userId} platform={platform} />
      </section>
    </>
  );
}
