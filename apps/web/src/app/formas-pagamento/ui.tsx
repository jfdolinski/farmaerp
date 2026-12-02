"use client";

import { useActionState, useEffect, useRef, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../produtos/ui";
import styles from "../terminais/page.module.css";
import { type PaymentFormState, savePaymentForm } from "./actions";
import { PAYMENT_KINDS, isCard } from "./kinds";

export interface PaymentFormRow {
  id: string;
  name: string;
  kind: string;
  card_brand: string | null;
  asks_authorization: boolean;
  fee_percent: string | number;
  settlement_days: number;
  position: number;
  active: boolean;
  used: boolean;
  updated_at: string;
  can_manage: boolean;
}

/** Número do banco (2.50) no jeito brasileiro (2,5). */
export const percentText = (value: string | number) =>
  Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 2 });

/** Cadastro (sem row) ou edição de uma forma. Bandeira só aparece no cartão; autorização no cartão e no PIX. */
export function PaymentFormEditor({ row }: { row?: PaymentFormRow }) {
  const [state, action, pending] = useActionState<PaymentFormState, FormData>(savePaymentForm, {});
  const [kind, setKind] = useState(row?.kind ?? "credit_card");
  const form = useRef<HTMLFormElement>(null);
  useEffect(() => {
    if (state.done && !row) form.current?.reset();
  }, [state, row]);
  // Usada numa venda, o tipo não muda (o banco recusa); vai escondido para a alteração.
  const kindLocked = row?.used ?? false;

  return (
    <form
      ref={form}
      action={action}
      onSubmit={keepValues(action)}
      onReset={() => setKind(row?.kind ?? "credit_card")}
      className={styles.stack}
    >
      {row && <input type="hidden" name="id" value={row.id} />}
      {kindLocked && <input type="hidden" name="kind" value={row?.kind} />}
      <div className={styles.inline}>
        <label>
          Nome no caixa
          <input name="name" required minLength={2} maxLength={40} size={22} defaultValue={row?.name} />
        </label>
        <label>
          Tipo
          <select
            name={kindLocked ? undefined : "kind"}
            value={kind}
            disabled={kindLocked}
            onChange={(event) => setKind(event.target.value)}
            title={kindLocked ? "Já usada numa venda: o tipo não muda." : undefined}
          >
            {PAYMENT_KINDS.map((option) => (
              <option key={option.value} value={option.value}>
                {option.label} (NFC-e {option.nfce})
              </option>
            ))}
          </select>
        </label>
        {isCard(kind) && (
          <label>
            Bandeira fixa (opcional)
            <input name="card_brand" maxLength={30} size={12} placeholder="Ex.: Visa" defaultValue={row?.card_brand ?? ""} />
          </label>
        )}
        {(isCard(kind) || kind === "pix") && (
          <label className={styles.check}>
            <input type="checkbox" name="asks_authorization" defaultChecked={row?.asks_authorization ?? false} />
            Pede o código de autorização
          </label>
        )}
      </div>
      <div className={styles.inline}>
        <label>
          Taxa (%)
          <input name="fee_percent" inputMode="decimal" size={6} defaultValue={row ? percentText(row.fee_percent) : "0"} />
        </label>
        <label>
          Dias para receber
          <input name="settlement_days" inputMode="numeric" size={4} defaultValue={row?.settlement_days ?? 0} />
        </label>
        <label>
          Ordem no caixa
          <input name="position" inputMode="numeric" size={4} defaultValue={row?.position ?? 0} />
        </label>
        {row && (
          <label>
            Situação
            <select name="active" defaultValue={row.active ? "true" : "false"}>
              <option value="true">Ativa</option>
              <option value="false">Inativa</option>
            </select>
          </label>
        )}
        <button type="submit" disabled={pending}>
          {row ? "Salvar" : "Cadastrar"}
        </button>
      </div>
      <ErrorNotice error={state.error} />
      {state.done && <p className={styles.success}>{row ? "Forma de pagamento salva." : "Forma de pagamento cadastrada."}</p>}
    </form>
  );
}
