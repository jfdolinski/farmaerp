import styles from "../../terminais/page.module.css";
import { dateTimeText } from "../labels";

/** Entrega pedida no caixa: o endereço e a situação do envio ao Flow. */
export interface SaleDeliveryInfo {
  address: string;
  contact_name: string | null;
  phone: string | null;
  note: string | null;
  status: "pending" | "sent" | "failed" | "cancelled";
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
};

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
        {delivery.status === "sent" && delivery.sent_at && ` em ${dateTimeText(delivery.sent_at)} (entrega ${delivery.external_id})`}
        {delivery.status === "pending" && delivery.attempts > 0 && ` · ${delivery.attempts} tentativa(s)`}
      </p>
      {delivery.last_error && delivery.status !== "sent" && <p className={styles.hint}>Último erro: {delivery.last_error}</p>}
    </section>
  );
}
