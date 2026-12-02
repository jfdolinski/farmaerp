import styles from "../../terminais/page.module.css";
import { dateTimeText } from "../labels";

/** Entrega pedida no caixa: o endereço e a situação do envio ao Flow. */
export interface SaleDeliveryInfo {
  address: string;
  contact_name: string | null;
  phone: string | null;
  note: string | null;
  status: "pending" | "sent" | "failed" | "cancelled" | "cancel_pending" | "cancel_sent" | "cancel_failed" | "channel";
  external_id: string | null;
  attempts: number;
  last_error: string | null;
  sent_at: string | null;
  created_at: string;
  /** Situação contada pelo Flow (aviso delivery.status) e a hora dela. */
  flow_status: "assigned" | "accepted" | "out_for_delivery" | "delivered" | "failed" | "cancelled" | null;
  flow_status_at: string | null;
  /** Forma da entrega, taxa e pagamento na entrega (com a baixa no caixa). */
  mode?: "normal" | "express" | "scheduled";
  scheduled_for?: string | null;
  fee?: number;
  payment_on_delivery?: boolean;
  change_for?: number | null;
  due?: number;
  settled_at?: string | null;
  receipts?: { method: string; amount: number }[];
  /** Romaneio e entregador contados pelo Flow; avisos do FarmaERP ao Flow (nota autorizada, baixa). */
  route_code?: string | null;
  driver_name?: string | null;
  accepted_sent_at?: string | null;
  finished_sent_at?: string | null;
  notice_error?: string | null;
  reference?: string | null;
  /** Entrega parada no Flow antes de virar chamada (aviso delivery.problem). */
  problem?: { code: string; fixed_in: "farmaerp" | "flow"; message: string; fix: string | null; detail: string | null; at: string } | null;
  /** Correções do endereço mandadas ao Flow pelo caixa. */
  address_changes?: { old_address: string; new_address: string; outcome: "sent" | "already_assigned"; by: string | null; at: string }[];
}

const MODES = { normal: "Normal", express: "Expressa", scheduled: "Agendada" } as const;
const METHODS: Record<string, string> = { cash: "dinheiro", credit_card: "crédito", debit_card: "débito", pix: "PIX" };
const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

const FLOW_STATUS: Record<NonNullable<SaleDeliveryInfo["flow_status"]>, string> = {
  assigned: "No romaneio, aguardando a saída",
  accepted: "Aceita pelo Flow",
  out_for_delivery: "Saiu para entrega",
  delivered: "Entregue",
  failed: "O entregador não conseguiu entregar",
  cancelled: "Cancelada no Flow",
};

const STATUS: Record<SaleDeliveryInfo["status"], string> = {
  pending: "Aguardando o envio ao Flow",
  sent: "Enviada ao Flow",
  failed: "O Flow recusou",
  cancelled: "Cancelada com a venda",
  cancel_pending: "Venda cancelada: avisando o Flow",
  cancel_sent: "Cancelada no Flow",
  cancel_failed: "O Flow não cancelou a entrega",
  channel: "Entrega do pedido do canal (o Flow já tem o pedido)",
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
      {delivery.reference && <p className={styles.hint}>Referência: {delivery.reference}</p>}
      {delivery.note && <p className={styles.hint}>Observação: {delivery.note}</p>}
      {delivery.problem && (
        <p className={styles.warning} id="entrega-problema">
          <strong>Parada no Flow:</strong> {delivery.problem.message}
          {delivery.problem.fix && ` ${delivery.problem.fix}`}
          {delivery.problem.detail && ` (detalhe: ${delivery.problem.detail})`}
          {delivery.problem.fixed_in === "farmaerp"
            ? " Corrija o endereço no caixa (Controle de entregas, Ctrl+E)."
            : " A correção é da loja, no Flow."}
        </p>
      )}
      {(delivery.address_changes ?? []).length > 0 && (
        <ul className={styles.hint}>
          {(delivery.address_changes ?? []).map((change, index) => (
            <li key={index}>
              Endereço corrigido em {dateTimeText(change.at)}
              {change.by ? ` por ${change.by}` : ""}: antes {`“${change.old_address}”`}
              {change.outcome === "already_assigned" ? " (a loja já tinha chamado o entregador no Flow)" : " (mandado ao Flow)"}
            </li>
          ))}
        </ul>
      )}
      {delivery.mode && (
        <p>
          {MODES[delivery.mode]}
          {delivery.scheduled_for && ` · para ${dateTimeText(delivery.scheduled_for)}`}
          {delivery.fee ? ` · taxa ${money(delivery.fee)}` : ""}
        </p>
      )}
      {delivery.payment_on_delivery && (
        <p>
          <strong>Pagar na entrega:</strong> {money(delivery.due ?? 0)}
          {delivery.change_for ? ` · troco para ${money(delivery.change_for)}` : ""}
          {delivery.settled_at
            ? ` · baixada em ${dateTimeText(delivery.settled_at)} (${(delivery.receipts ?? [])
                .map((r) => `${METHODS[r.method] ?? r.method} ${money(r.amount)}`)
                .join(", ")})`
            : " · aguardando a baixa no caixa"}
        </p>
      )}
      <p>
        <strong>{STATUS[delivery.status]}</strong>
        {IN_FLOW.has(delivery.status) && delivery.sent_at && ` · enviada em ${dateTimeText(delivery.sent_at)} (entrega ${delivery.external_id} no Flow)`}
        {(delivery.status === "pending" || delivery.status === "cancel_pending") && delivery.attempts > 0 && ` · ${delivery.attempts} tentativa(s)`}
      </p>
      {delivery.flow_status && delivery.flow_status_at && (
        <p className={delivery.flow_status === "failed" ? styles.warning : undefined}>
          No Flow: <strong>{FLOW_STATUS[delivery.flow_status]}</strong> · {dateTimeText(delivery.flow_status_at)}
        </p>
      )}
      {(delivery.route_code || delivery.driver_name) && (
        <p>
          {[delivery.route_code && `Romaneio ${delivery.route_code}`, delivery.driver_name && `entregador: ${delivery.driver_name}`]
            .filter(Boolean)
            .join(" · ")}
        </p>
      )}
      {(delivery.accepted_sent_at || delivery.finished_sent_at) && (
        <p className={styles.hint}>
          Flow avisado:{" "}
          {[
            delivery.accepted_sent_at && `nota autorizada em ${dateTimeText(delivery.accepted_sent_at)}`,
            delivery.finished_sent_at && `baixa em ${dateTimeText(delivery.finished_sent_at)}`,
          ]
            .filter(Boolean)
            .join(" · ")}
        </p>
      )}
      {delivery.notice_error && <p className={styles.hint}>Último aviso ao Flow: {errorText(delivery.notice_error)}</p>}
      {delivery.last_error && delivery.status !== "sent" && delivery.status !== "cancel_sent" && (
        <p className={styles.hint}>Motivo: {errorText(delivery.last_error)}</p>
      )}
    </section>
  );
}
