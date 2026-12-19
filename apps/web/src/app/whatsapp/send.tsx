import Link from "next/link";
import { apiFetch } from "@/lib/api";
import styles from "../terminais/page.module.css";
import { failureText, MESSAGE_STATUS, phoneText, type WhatsappRecipient } from "./labels";
import { SendForm } from "./send-form";

const moment = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

/**
 * Mensagem avulsa no cadastro do cliente ou do fornecedor. Só aparece para quem tem a permissão de
 * enviar; a mensagem vai para o telefone do cadastro e entra na fila da filial.
 */
export async function WhatsappSendSection({ target, id, consentHref }: { target: "customer" | "supplier"; id: string; consentHref?: string }) {
  const result = await apiFetch<WhatsappRecipient>(`/admin/whatsapp/recipients/${target}/${encodeURIComponent(id)}`);
  if (!result.ok || !result.data.can_send) return null;
  const { phone, consent, blocked, branches = [], recent = [] } = result.data;
  const who = target === "customer" ? "O cliente" : "O fornecedor";

  let obstacle: React.ReactNode = null;
  if (!phone) obstacle = <>{who} não tem um telefone válido no cadastro. Informe o telefone com DDD para enviar.</>;
  else if (blocked) obstacle = <>Este número pediu para não receber mensagens.</>;
  else if (target === "customer" && !consent)
    obstacle = (
      <>
        O cliente ainda não autorizou receber mensagens pelo WhatsApp.{" "}
        {consentHref && <Link href={consentHref}>Registrar a autorização</Link>}
      </>
    );
  else if (branches.length === 0)
    obstacle = (
      <>
        Nenhuma das suas filiais tem WhatsApp ligado. Quem administra liga em <Link href="/whatsapp">Administração › WhatsApp</Link>.
      </>
    );

  return (
    <section className={styles.card}>
      <h2>WhatsApp</h2>
      {phone && <p className={styles.hint}>A mensagem vai para {phoneText(phone)}, o telefone do cadastro.</p>}
      {obstacle ? <p className={styles.hint}>{obstacle}</p> : <SendForm target={target} id={id} branches={branches} />}
      {recent.length > 0 && (
        <details className={styles.reason}>
          <summary>Últimas mensagens enviadas por aqui</summary>
          <ul>
            {recent.map((message) => (
              <li key={message.id}>
                {moment(message.created_at)} · {MESSAGE_STATUS[message.status] ?? message.status}
                {message.last_error && message.status !== "sent" ? ` (${failureText(message.last_error)})` : ""}
                {message.requested_by ? ` · ${message.requested_by}` : ""} · {message.branch_name}
                <br />
                {message.body}
              </li>
            ))}
          </ul>
        </details>
      )}
    </section>
  );
}
