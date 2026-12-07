"use client";

import { useActionState, useEffect, useRef, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import { type PaymentFormState, savePaymentForm } from "./actions";
import { PAYMENT_KINDS, isCard, percentText } from "./kinds";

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
  pix_key: string | null;
  pix_name: string | null;
  pix_city: string | null;
}

/** Cadastro (sem row) ou edição de uma forma. Bandeira só aparece no cartão; autorização no cartão e no PIX. */
export function PaymentFormEditor({ row }: { row?: PaymentFormRow }) {
  const [state, action, pending] = useActionState<PaymentFormState, FormData>(savePaymentForm, {});
  const [kind, setKind] = useState(row?.kind ?? "credit_card");
  const [qrCode, setQrCode] = useState(Boolean(row?.pix_key));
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
      onReset={() => {
        setKind(row?.kind ?? "credit_card");
        setQrCode(Boolean(row?.pix_key));
      }}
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
      {kind === "pix" && (
        <label className={styles.check}>
          <input type="checkbox" checked={qrCode} onChange={(event) => setQrCode(event.target.checked)} />
          Receber por QR Code (o caixa mostra o QR com o valor para o cliente pagar pelo banco)
        </label>
      )}
      {kind === "pix" && qrCode && (
        <div className={styles.inline}>
          <label>
            Chave Pix
            <input
              name="pix_key"
              required
              maxLength={77}
              size={30}
              placeholder="E-mail, CPF/CNPJ, +55 e celular ou chave aleatória"
              defaultValue={row?.pix_key ?? ""}
            />
          </label>
          <label>
            Nome de quem recebe
            <input name="pix_name" required maxLength={25} size={25} defaultValue={row?.pix_name ?? ""} />
            <small>Até 25 letras, sem acento no Pix.</small>
          </label>
          <label>
            Cidade de quem recebe
            <input name="pix_city" required maxLength={15} size={15} defaultValue={row?.pix_city ?? ""} />
            <small>Até 15 letras.</small>
          </label>
        </div>
      )}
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
