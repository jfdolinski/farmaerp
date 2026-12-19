import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { SignupTable, type SignupRow } from "./lists";

export type { SignupRow } from "./lists";

/** Cadastros feitos na tela de entrada ("Cadastre-se"), do mais novo para o mais antigo. */
export function SignupList({ result, userId }: { result: { ok: true; data: SignupRow[] } | { ok: false; error: ApiError }; userId: string }) {
  return (
    <section className={styles.card}>
      <h2>Cadastros</h2>
      <p className={styles.hint}>
        Quem se cadastrou pela tela de entrada. O e-mail de finalizar só sai quando o CNPJ é de uma filial cliente com
        e-mail configurado; os outros ficam aqui como contato. O cadastro não cria usuário. O nome, o e-mail e o
        WhatsApp são apagados 90 dias depois do cadastro.
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {result.ok && result.data.length === 0 && <p className={styles.hint}>Nenhum cadastro ainda.</p>}
      {result.ok && result.data.length > 0 && <SignupTable rows={result.data} userId={userId} />}
    </section>
  );
}
