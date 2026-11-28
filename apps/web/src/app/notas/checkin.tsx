"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { acceptCheckin, CheckinState, submitCheckin } from "./checkin-actions";
import { dateTimeText, moneyText, quantityText } from "./format";

export interface CheckinItem {
  item_id: string;
  item_number: number;
  description: string;
  supplier_code: string;
  barcode: string | null;
  unit: string;
  product_name?: string;
  divergent?: boolean;
  invoice_quantity?: number;
  counted_quantity?: number;
}

export interface Checkin {
  status: "divergent" | "done" | "accepted" | null;
  attempts: number | null;
  blocker: "status" | "cancelled" | "unlinked" | "unconfirmed" | null;
  counted_by: string | null;
  counted_at: string | null;
  accepted_by: string | null;
  accepted_at: string | null;
  accept_reason: string | null;
  can_count: boolean;
  can_accept: boolean;
  items: CheckinItem[];
  shortages: { item_number: number; description: string; quantity: number; value: number; status: string }[];
}

const BLOCKERS: Record<string, string> = {
  status: "A nota não está mais em conferência.",
  cancelled: "A nota foi cancelada pelo emitente.",
  unlinked: "Ligue todos os itens a produtos (aba Itens) antes de conferir.",
  unconfirmed: "Espere a confirmação da Sefaz antes de conferir.",
};

/** A contagem cega: a lista dos itens sem a quantidade da nota. */
function CountForm({ invoiceId, checkin }: { invoiceId: string; checkin: Checkin }) {
  const [state, action, pending] = useActionState<CheckinState, FormData>(submitCheckin, {});
  const recount = checkin.status === "divergent";
  return (
    <form action={action} className={styles.stack} autoComplete="off">
      <input type="hidden" name="id" value={invoiceId} />
      <p className={styles.hint}>
        Conte a mercadoria e digite a quantidade de cada item na unidade da nota (caixa, frasco...). A quantidade da nota não aparece
        de propósito: a conferência é cega.
      </p>
      {recount && (
        <p className={styles.warning}>
          A {checkin.attempts}ª contagem não bateu nos itens marcados. Conte de novo; se continuar diferente, quem tem a permissão aceita
          a divergência.
        </p>
      )}
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Item</th>
              <th>Produto</th>
              <th>Código do fornecedor</th>
              <th>Código de barras</th>
              <th>Unidade</th>
              <th>Contado</th>
            </tr>
          </thead>
          <tbody>
            {checkin.items.map((item) => (
              <tr key={item.item_id}>
                <td>
                  {item.item_number}
                  {item.divergent && <small className={styles.warning}>Não bateu</small>}
                </td>
                <td>
                  {item.product_name ?? item.description}
                  {item.product_name && item.product_name !== item.description && <small>{item.description}</small>}
                </td>
                <td>{item.supplier_code}</td>
                <td>{item.barcode ?? ""}</td>
                <td>{item.unit}</td>
                <td>
                  <input
                    name={`q-${item.item_id}`}
                    required
                    inputMode="decimal"
                    size={8}
                    pattern="[0-9.]{1,11}(,[0-9]{1,4})?|[0-9]{1,8}(\.[0-9]{1,4})?"
                    aria-label={`Quantidade contada do item ${item.item_number}`}
                  />
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <div>
        <button type="submit" disabled={pending}>
          {pending ? "Conferindo..." : recount ? "Enviar a recontagem" : "Fazer check-in"}
        </button>
      </div>
      {state.result?.status === "done" && <p className={styles.success}>Check-in feito: a contagem bateu com a nota.</p>}
      {state.result?.status === "divergent" && (
        <p className={styles.warning}>
          {state.result.divergent.length} {state.result.divergent.length === 1 ? "item não bateu" : "itens não bateram"} com a nota.
        </p>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Aceite da divergência, com o motivo: a nota fica como entrada com erro. */
function AcceptForm({ invoiceId }: { invoiceId: string }) {
  const [state, action, pending] = useActionState<CheckinState, FormData>(acceptCheckin, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={invoiceId} />
      <p>
        Aceitar a divergência faz a nota entrar como <strong>entrada com erro</strong>: o estoque entra pela quantidade contada (o custo por
        unidade continua o da nota) e a falta vira <strong>devolução ao fornecedor pendente</strong>.
      </p>
      <label>
        Motivo
        <textarea name="reason" required maxLength={500} rows={2} placeholder="Ex.: faltaram 2 caixas na entrega; motorista ciente" />
      </label>
      <div>
        <button type="submit" disabled={pending}>
          {pending ? "Aceitando..." : "Aceitar a divergência"}
        </button>
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

export function CheckinSection({ invoiceId, checkin }: { invoiceId: string; checkin: Checkin }) {
  const finished = checkin.status === "done" || checkin.status === "accepted";
  return (
    <section className={styles.card}>
      <h2>Conferência (check-in)</h2>
      {checkin.status === "done" && (
        <p className={styles.success}>
          Check-in feito por {checkin.counted_by} em {checkin.counted_at ? dateTimeText(checkin.counted_at) : ""}: a contagem bateu com a nota.
        </p>
      )}
      {checkin.status === "accepted" && (
        <p className={styles.warning}>
          Entrada com erro: divergência aceita por {checkin.accepted_by} em {checkin.accepted_at ? dateTimeText(checkin.accepted_at) : ""} (
          {checkin.accept_reason}). O estoque entra pela quantidade contada.
        </p>
      )}
      {!finished && checkin.blocker && <p className={styles.warning}>{BLOCKERS[checkin.blocker] ?? checkin.blocker}</p>}
      {!finished && !checkin.blocker && checkin.can_count && <CountForm invoiceId={invoiceId} checkin={checkin} />}
      {!finished && !checkin.blocker && !checkin.can_count && (
        <p className={styles.hint}>Você não tem permissão para fazer a conferência desta nota.</p>
      )}
      {checkin.status === "divergent" && checkin.can_accept && <AcceptForm invoiceId={invoiceId} />}

      {finished && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Item</th>
                <th>Produto</th>
                <th>Unidade</th>
                <th>Na nota</th>
                <th>Contado</th>
              </tr>
            </thead>
            <tbody>
              {checkin.items.map((item) => (
                <tr key={item.item_id}>
                  <td>{item.item_number}</td>
                  <td>{item.product_name ?? item.description}</td>
                  <td>{item.unit}</td>
                  <td>{quantityText(item.invoice_quantity ?? null)}</td>
                  <td className={item.divergent ? styles.warning : undefined}>{quantityText(item.counted_quantity ?? null)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {checkin.shortages.length > 0 && (
        <>
          <h3>Devolução ao fornecedor pendente</h3>
          <p className={styles.hint}>A falta da conferência. A NF-e de devolução dessa falta é emitida depois.</p>
          <ul className={styles.bullets}>
            {checkin.shortages.map((shortage) => (
              <li key={shortage.item_number}>
                Item {shortage.item_number} ({shortage.description}): faltaram {quantityText(shortage.quantity)}, {moneyText(shortage.value)}
              </li>
            ))}
          </ul>
        </>
      )}
    </section>
  );
}
