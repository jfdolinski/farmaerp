import { getError } from "@farmaerp/error-catalog";
import styles from "../../terminais/page.module.css";
import { alertText, brl, dateTimeText } from "../labels";

/** Evento da linha do tempo da venda, como o banco manda (app.sale_audit). */
export interface AuditEvent {
  at: string;
  kind: string;
  data: Record<string, unknown>;
}

const FLOW_STATUS: Record<string, string> = {
  assigned: "entrou num romaneio",
  accepted: "aceita",
  out_for_delivery: "saiu para entrega",
  delivered: "entregue",
  failed: "o entregador não conseguiu entregar",
  cancelled: "cancelada no Flow",
};
const NOTE_STATUS: Record<string, string> = {
  rejected: "recusada pela Sefaz",
  pending: "enviada sem resposta da Sefaz",
  contingency: "em contingência, esperando a transmissão",
};
const RESEND_STATUS: Record<string, string> = {
  authorized: "autorizada",
  refused: "recusada",
  unavailable: "sem resposta da Sefaz",
  failed: "não foi enviada",
  expired: "ficou sem resultado",
};
const MODES: Record<string, string> = { normal: "normal", express: "expressa", scheduled: "agendada" };
const DESTINATIONS: Record<string, string> = { cash: "dinheiro", credit: "crédito para nova compra", agreement: "convênio" };
const EMAIL_STATUS: Record<string, string> = {
  sent: "enviado",
  pending: "na fila",
  failed: "não enviado",
  skipped: "não enviado",
};

const text = (value: unknown) => (value === null || value === undefined ? "" : String(value));
const quantity = (value: unknown) => Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 3 });
const product = (d: Record<string, unknown>) => `${text(d.product)}${d.product_code ? ` (código ${text(d.product_code)})` : ""}`;
const note = (model: unknown) => (model === "55" ? "NF-e" : "NFC-e");

/** O evento em palavras. */
export function auditText(event: AuditEvent): string {
  const d = event.data;
  switch (event.kind) {
    case "sold":
      return `Venda feita no caixa por ${text(d.operator)}.`;
    case "received":
      return "Venda recebida na central.";
    case "alert":
      return `${d.line !== null && d.line !== undefined ? `Item ${d.line}: ` : ""}${alertText(text(d.alert), (d.detail as Record<string, unknown>) ?? {})}`;
    case "nfce_pending": {
      const reason = getError(text(d.code));
      return `Nota não emitida: ${reason.message}${d.detail ? ` (${text(d.detail)})` : ""} · código ${text(d.code)}.`;
    }
    case "nfce_emitted":
      return `${note(d.model)} série ${text(d.series)} nº ${text(d.number)} emitida${d.contingency ? " em contingência" : ""}${d.environment === 2 ? " (homologação)" : ""}.`;
    case "nfce_authorized":
      return `${note(d.model)} autorizada pela Sefaz${d.protocol ? `, protocolo ${text(d.protocol)}` : ""}.`;
    case "nfce_status":
      return `${note(d.model)} ${NOTE_STATUS[text(d.status)] ?? text(d.status)}${d.status_code || d.reason ? `: ${[d.status_code, d.reason].filter(Boolean).join(" ")}` : ""}.`;
    case "nfce_resend": {
      const outcome = [RESEND_STATUS[text(d.status)] ?? "em andamento", text(d.message)].filter(Boolean).join(" · ").replace(/\.$/, "");
      // Tentativas de antes do registro por pessoa trazem só a contagem.
      if (!("automatic" in d)) return `Reenvio pela central (${text(d.attempts)} tentativa(s)): ${outcome}.`;
      return `Reenvio ${d.automatic ? "automático " : ""}à Sefaz pela central${d.by ? `, por ${text(d.by)}` : ""}: ${outcome}.`;
    }
    case "nfce_canceled":
      return `${note(d.model)} cancelada${d.note ? `: ${text(d.note)}` : ""}.`;
    case "delivery":
      return `Entrega ${MODES[text(d.mode)] ?? text(d.mode)} pedida no caixa${d.on_delivery ? ", a pagar na entrega" : ""}.`;
    case "delivery_sent":
      return `Entrega enviada ao Flow (número ${text(d.external_id)}).`;
    case "delivery_error":
      return `O envio ao Flow não deu certo (${text(d.attempts)} tentativa(s)): ${text(d.error)}.`;
    case "flow_status":
      return `Flow: ${FLOW_STATUS[text(d.status)] ?? text(d.status)}${d.route ? ` · romaneio ${text(d.route)}` : ""}${d.driver ? ` · entregador ${text(d.driver)}` : ""}.`;
    case "flow_accepted":
      return "Flow avisado: nota autorizada, pode sair para a entrega.";
    case "flow_finished":
      return "Flow avisado: entrega baixada no caixa.";
    case "flow_notice_error":
      return `Último aviso ao Flow não deu certo: ${text(d.error)}.`;
    case "delivery_settled":
      return `Entrega baixada no caixa${d.by ? ` por ${text(d.by)}` : ""}.`;
    case "email":
      return `E-mail da compra ${EMAIL_STATUS[text(d.status)] ?? text(d.status)}${d.to ? ` para ${text(d.to)}` : ""}${d.error ? `: ${text(d.error)}` : ""}.`;
    case "nfce_resend_requested":
      return `Pedido ao caixa para reenviar a nota${d.by ? ` por ${text(d.by)}` : ""}.`;
    case "nfce_resend_result":
      return d.status === "done"
        ? "O caixa reenviou a nota."
        : `O caixa não conseguiu reenviar a nota: ${d.code ? getError(text(d.code)).message : ""}${d.detail ? ` (${text(d.detail)})` : ""}.`;
    case "checkout_quantity":
      return `Conferência: ${quantity(d.quantity)} de ${product(d)} informada à mão por ${text(d.by)}.`;
    case "checkout_added":
      return `Conferência: ${product(d)} lido fora do orçamento e incluído na venda (${quantity(d.quantity)}) por ${text(d.by)}.`;
    case "checkout_reset":
      return `Conferência reiniciada por ${text(d.by)}.`;
    case "checkout_release":
      return `Venda finalizada sem conferir todo o orçamento, liberada por ${text(d.by)}.`;
    case "checkout_complete":
      return `Orçamento conferido no caixa por ${text(d.by)}.`;
    case "canceled":
      return `Venda cancelada${d.by ? ` por ${text(d.by)}` : ""}: ${text(d.reason)}.`;
    case "return":
      return `Devolução ${text(d.code)} de ${brl(d.total as number)} (${DESTINATIONS[text(d.destination)] ?? text(d.destination)}).`;
    default:
      return event.kind;
  }
}

/** Tipos que pedem atenção (alerta, recusa, erro). */
const WARNINGS = new Set(["alert", "nfce_pending", "nfce_status", "delivery_error", "flow_notice_error", "checkout_release", "canceled"]);

export function SaleAuditSection({ events }: { events: AuditEvent[] }) {
  return (
    <section className={styles.card}>
      <h2>Auditoria</h2>
      {events.length === 0 ? (
        <p className={styles.hint}>Nada registrado para esta venda.</p>
      ) : (
        <ol className={styles.bullets} id="auditoria-venda">
          {events.map((event, index) => (
            <li key={index} className={WARNINGS.has(event.kind) ? styles.warning : undefined}>
              <strong>{dateTimeText(event.at)}</strong> · {auditText(event)}
            </li>
          ))}
        </ol>
      )}
    </section>
  );
}
