import styles from "../../terminais/page.module.css";
import { dateTimeText } from "../labels";

/** Entrega pedida no caixa: o endereço e a situação do envio ao Flow. */
export interface SaleDeliveryInfo {
  address: string;
  contact_name: string | null;
  phone: string | null;
  note: string | null;
  status: "pending" | "sent" | "failed" | "cancelled" | "cancel_pending" | "cancel_sent" | "cancel_failed";
  external_id: string | null;
  attempts: number;
  last_error: string | null;
  sent_at: string | null;
  created_at: string;
}

const STATUS: Record<SaleDeliveryInfo["status"], string> = {
  pending: "Aguardando o envio ao Flow",
  sent: "Enviada ao Flow",
  failed: "O Flow recusou",
  cancelled: "Cancelada com a venda",
  cancel_pending: "Venda cancelada: avisando o Flow",
  cancel_sent: "Cancelada no Flow",
  cancel_failed: "O Flow não cancelou a entrega",
};

/** Motivos que o FarmaERP grava sozinho, em palavras. */
const ERRORS: Record<string, string> = {
  timeout: "o Flow demorou a responder",
  network: "sem conexão com o Flow",
  invalid_response: "resposta do Flow fora do formato",
  "fila antiga": "a venda é anterior à ligação com o Flow",
  "tentativas esgotadas": "o Flow não respondeu depois de várias tentativas",
  "HTTP 409 ALREADY_DELIVERED": "a entrega já tinha sido feita",
};
const errorText = (value: string) => ERRORS[value] ?? value;

/** Situações em que a entrega já está no Flow (tem o número de lá). */
const IN_FLOW = new Set<SaleDeliveryInfo["status"]>(["sent", "cancel_pending", "cancel_sent", "cancel_failed"]);

/** Telefone com DDD: (41) 99999-0000 ou (41) 3333-4444. */
function phoneText(digits: string): string {
  const match = /^(\d{2})(\d{4,5})(\d{4})$/.exec(digits);
  return match ? `(${match[1]}) ${match[2]}-${match[3]}` : digits;
}

export function SaleDeliverySection({ delivery }: { delivery: SaleDeliveryInfo }) {
  return (
    <section className={styles.card}>
      <h2>Entrega</h2>
      <p>
        {delivery.address}
        {delivery.contact_name && ` · ${delivery.contact_name}`}
        {delivery.phone && ` · ${phoneText(delivery.phone)}`}
      </p>
      {delivery.note && <p className={styles.hint}>Observação: {delivery.note}</p>}
      <p>
        <strong>{STATUS[delivery.status]}</strong>
        {IN_FLOW.has(delivery.status) && delivery.sent_at && ` · enviada em ${dateTimeText(delivery.sent_at)} (entrega ${delivery.external_id} no Flow)`}
        {(delivery.status === "pending" || delivery.status === "cancel_pending") && delivery.attempts > 0 && ` · ${delivery.attempts} tentativa(s)`}
      </p>
      {delivery.last_error && delivery.status !== "sent" && delivery.status !== "cancel_sent" && (
        <p className={styles.hint}>Motivo: {errorText(delivery.last_error)}</p>
      )}
    </section>
  );
}
