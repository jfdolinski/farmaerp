import { ErrorNotice } from "../error-notice";
import type { ApiError } from "@/lib/api";
import styles from "../terminais/page.module.css";

export interface SignupRow {
  id: string;
  cnpj: string;
  /** Nome, e-mail e WhatsApp somem 90 dias depois do cadastro (retenção). */
  name: string | null;
  email: string | null;
  whatsapp: string | null;
  status: "unknown_cnpj" | "no_mail" | "limited" | "pending" | "sent" | "failed" | "confirmed";
  client_name: string | null;
  branch_name: string | null;
  last_error: string | null;
  created_at: string;
  sent_at: string | null;
  confirmed_at: string | null;
  anonymized_at: string | null;
  /** Chegou depois da última vez que este administrador abriu a lista. */
  is_new: boolean;
}

const STATUS: Record<SignupRow["status"], string> = {
  confirmed: "Finalizado",
  sent: "E-mail enviado, aguardando finalizar",
  pending: "Na fila de envio",
  failed: "E-mail não enviado",
  limited: "Sem envio (limite de envios da filial)",
  no_mail: "Sem envio (filial sem e-mail configurado)",
  unknown_cnpj: "CNPJ não é cliente",
};

const dateTime = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });
const formatCnpj = (value: string) => value.replace(/^([0-9A-Z]{2})([0-9A-Z]{3})([0-9A-Z]{3})([0-9A-Z]{4})(\d{2})$/, "$1.$2.$3/$4-$5");
const formatPhone = (value: string) => value.replace(/^(\d{2})(\d{4,5})(\d{4})$/, "($1) $2-$3");

/** Cadastros feitos na tela de entrada ("Cadastre-se"), do mais novo para o mais antigo. */
export function SignupList({ result }: { result: { ok: true; data: SignupRow[] } | { ok: false; error: ApiError } }) {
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
      {result.ok && result.data.length > 0 && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Quando</th>
                <th>Nome</th>
                <th>CNPJ</th>
                <th>Cliente</th>
                <th>E-mail</th>
                <th>WhatsApp</th>
                <th>Situação</th>
              </tr>
            </thead>
            <tbody>
              {result.data.map((row) => (
                <tr key={row.id}>
                  <td>
                    {dateTime(row.created_at)}
                    {row.is_new && <small className={styles.warning}>Novo</small>}
                  </td>
                  <td>{row.name ?? "Dados removidos"}</td>
                  <td>{formatCnpj(row.cnpj)}</td>
                  <td>
                    {row.client_name ?? "—"}
                    {row.branch_name && <small>{row.branch_name}</small>}
                  </td>
                  <td>{row.email ?? "—"}</td>
                  <td>{row.whatsapp ? formatPhone(row.whatsapp) : "—"}</td>
                  <td>
                    {STATUS[row.status]}
                    {row.status === "confirmed" && row.confirmed_at && <small>em {dateTime(row.confirmed_at)}</small>}
                    {row.status === "failed" && row.last_error && <small>{row.last_error}</small>}
                    {row.anonymized_at && <small>dados removidos em {dateTime(row.anonymized_at)}</small>}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}
