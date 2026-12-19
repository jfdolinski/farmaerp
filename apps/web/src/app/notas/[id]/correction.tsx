import styles from "../../terminais/page.module.css";
import { dateTimeText } from "../format";
import { CorrectionText, DismissCorrectionForm, PurchaseCorrection, RequestCorrectionButton, WhatsappCorrectionButton } from "../correction-ui";

const STATUS: Record<PurchaseCorrection["status"], string> = {
  open: "A pedir ao fornecedor",
  requested: "Pedida ao fornecedor",
  received: "Carta recebida: confira se cobre tudo",
  dismissed: "Dispensada",
};

/**
 * Carta de correção do fornecedor: o que a entrada corrigiu (lote, validade ou MS), o pedido pronto
 * (texto e PDF) e a situação. Só o emitente da nota pode emitir a CC-e.
 */
export function CorrectionSection({
  invoiceId,
  correction,
  emailEnabled,
  canWhatsapp,
}: {
  invoiceId: string;
  correction: PurchaseCorrection;
  emailEnabled: boolean;
  /** Quem vê a tela pode enviar mensagens pelo WhatsApp. */
  canWhatsapp: boolean;
}) {
  const email = correction.email;
  const open = correction.status === "open" || correction.status === "requested";
  return (
    <>
      <section className={styles.card}>
        <h2>{STATUS[correction.status]}</h2>
        {correction.overdue && (
          <p className={styles.warning}>
            Pedida há mais de {correction.reminder_days} dias e a carta ainda não chegou: cobre o fornecedor.
          </p>
        )}
        <p className={styles.hint}>
          {correction.status === "requested" && correction.requested_at && (
            <>
              Pedida em {dateTimeText(correction.requested_at)}
              {correction.request_channel === "email"
                ? " por e-mail, pela central"
                : `${correction.request_channel === "whatsapp" ? " pelo WhatsApp" : ""}${correction.requested_by ? ` por ${correction.requested_by}` : ""}`}
              {correction.due_at && ` · cobrar a partir de ${dateTimeText(correction.due_at)}`}.
            </>
          )}
          {correction.status === "open" && !email && "Mande o pedido ao fornecedor (texto ou PDF) e marque como pedida."}
          {correction.status === "dismissed" &&
            `Dispensada${correction.dismissed_by ? ` por ${correction.dismissed_by}` : ""}${correction.dismissed_at ? ` em ${dateTimeText(correction.dismissed_at)}` : ""}: ${correction.dismiss_reason ?? ""}`}
          {correction.status === "received" && correction.received_at && `Chegou em ${dateTimeText(correction.received_at)}.`}
        </p>
        {email && correction.status === "open" && email.status === "pending" && (
          <p className={emailEnabled ? styles.hint : styles.warning}>
            {emailEnabled
              ? `A central vai mandar o pedido para ${email.to} sozinha${email.attempts > 0 ? ` (tentativa ${email.attempts}${email.last_error ? `: ${email.last_error}` : ""})` : ""}.`
              : `O pedido por e-mail para ${email.to} espera a filial ligar "Enviar os pedidos de carta de correção" em E-mail das filiais. Enquanto isso, mande pelo canal de sempre e marque como pedida.`}
          </p>
        )}
        {email && email.status === "failed" && correction.status === "open" && (
          <p className={styles.warning}>
            O e-mail para {email.to} não foi aceito depois de {email.attempts} tentativas ({email.last_error ?? "sem motivo"}): mande
            pelo canal de sempre e marque como pedida.
          </p>
        )}
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Item</th>
                <th>O que corrigir</th>
                <th>Na nota</th>
                <th>O certo</th>
              </tr>
            </thead>
            <tbody>
              {correction.lines.map((line) => (
                <tr key={`${line.item_number}-${line.field}`}>
                  <td>
                    {line.item_number} · {line.description}
                  </td>
                  <td>{line.field === "batch" ? "Lote e validade" : "Registro no Ministério da Saúde"}</td>
                  <td>{line.invoice_value}</td>
                  <td>{line.correct_value}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </section>
      {correction.letters.length > 0 && (
        <section className={styles.card}>
          <h2>Cartas de correção do fornecedor</h2>
          <p className={styles.hint}>Chegaram pela Sefaz. A mais recente vale: confira se ela traz todas as correções acima.</p>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Carta</th>
                  <th>Correção</th>
                  <th>Protocolo</th>
                  <th>Registrada</th>
                </tr>
              </thead>
              <tbody>
                {correction.letters.map((letter) => (
                  <tr key={letter.sequence}>
                    <td>{letter.sequence}</td>
                    <td>{letter.correction ?? "A Sefaz mandou só o resumo: o texto chega com a carta completa (ou peça o PDF ao fornecedor)."}</td>
                    <td>{letter.protocol ?? "—"}</td>
                    <td>{letter.registered_at ? dateTimeText(letter.registered_at) : "—"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>
      )}
      <section className={styles.card}>
        <h2>Pedido ao fornecedor</h2>
        <CorrectionText text={correction.text} />
        <p>
          <a href={`/notas/${invoiceId}/pedido-carta-correcao`}>Baixar o pedido em PDF</a>
        </p>
        {correction.can_manage && open && (
          <div className={styles.stack}>
            {canWhatsapp && <WhatsappCorrectionButton invoiceId={invoiceId} />}
            {correction.status === "open" && <RequestCorrectionButton invoiceId={invoiceId} />}
            <DismissCorrectionForm invoiceId={invoiceId} />
          </div>
        )}
      </section>
    </>
  );
}
