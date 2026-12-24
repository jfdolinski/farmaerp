"use client";

import Link from "next/link";
import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { KINDS } from "../exportar-xml/labels";
import kindStyles from "../exportar-xml/page.module.css";
import styles from "../terminais/page.module.css";
import { type AccountantFormState, saveAccountant, sendNow } from "./actions";
import { type AccountantCompany, documentText, monthOptions, monthText, OPEN, phoneText } from "./labels";

/** Cadastro do contador da empresa e a configuração do envio automático. */
export function AccountantForm({ company }: { company: AccountantCompany }) {
  const [state, action, pending] = useActionState<AccountantFormState, FormData>(saveAccountant, {});
  const saved = company.accountant;
  // Campos guardados no estado: depois de um erro ao salvar, o que foi digitado continua na tela.
  const [fields, setFields] = useState({
    name: saved?.name ?? "",
    document: documentText(saved?.document ?? null),
    crc: saved?.crc ?? "",
    phone: phoneText(saved?.phone ?? null),
    emails: (saved?.emails ?? []).join("\n"),
    sendDay: String(saved?.send_day ?? 1),
    senderBranchId: saved?.sender_branch_id ?? "",
  });
  const field = (name: keyof typeof fields) => ({
    name,
    value: fields[name],
    onChange: (event: { target: { value: string } }) => setFields((current) => ({ ...current, [name]: event.target.value })),
  });
  const [auto, setAuto] = useState(saved?.auto_send ?? false);
  const [kinds, setKinds] = useState<string[]>(saved?.kinds ?? KINDS.map((kind) => kind.id));
  const toggle = (id: string) => setKinds((current) => (current.includes(id) ? current.filter((kind) => kind !== id) : [...current, id]));
  const noSender = company.senders.length === 0;

  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="companyId" value={company.id} />
      <div className={styles.grid}>
        <label>
          Nome do escritório ou do contador
          <input {...field("name")} minLength={2} maxLength={120} required />
        </label>
        <label>
          CNPJ ou CPF (opcional)
          <input {...field("document")} maxLength={18} inputMode="numeric" />
        </label>
        <label>
          CRC (opcional)
          <input {...field("crc")} maxLength={30} />
        </label>
        <label>
          Telefone (opcional)
          <input {...field("phone")} maxLength={20} inputMode="tel" />
        </label>
      </div>
      <label>
        E-mails que recebem os arquivos (um por linha, até 5)
        <textarea {...field("emails")} rows={3} required data-keep-case />
      </label>
      <fieldset className={styles.fieldset}>
        <legend>Envio automático</legend>
        <label className={styles.check}>
          <input type="checkbox" name="autoSend" checked={auto} onChange={(event) => setAuto(event.target.checked)} />
          <span>Enviar os XML do mês anterior ao contador todo mês, de madrugada</span>
        </label>
        <div className={styles.grid}>
          <label>
            Dia do mês em que envia
            <select {...field("sendDay")}>
              {Array.from({ length: 28 }, (_, index) => (
                <option key={index + 1} value={index + 1}>Dia {index + 1}</option>
              ))}
            </select>
          </label>
          <label>
            E-mail que envia
            <select {...field("senderBranchId")}>
              <option value="">Primeira filial com e-mail configurado</option>
              {company.senders.map((sender) => (
                <option key={sender.id} value={sender.id}>{sender.name} ({sender.address})</option>
              ))}
            </select>
          </label>
        </div>
        {noSender && (
          <p className={styles.hint}>
            Nenhuma filial desta empresa tem e-mail configurado: o envio só funciona depois de salvar a conta e a senha em{" "}
            <Link href="/email">Administração › E-mail das filiais</Link>.
          </p>
        )}
      </fieldset>
      <fieldset className={styles.fieldset}>
        <legend>O que vai no arquivo</legend>
        <div className={kindStyles.kinds}>
          {KINDS.map((kind) => (
            <label key={kind.id} className={styles.check} title={kind.hint}>
              <input type="checkbox" name="kinds" value={kind.id} checked={kinds.includes(kind.id)} onChange={() => toggle(kind.id)} />
              <span>
                {kind.label}
                <small className={kindStyles.kindHint}>{kind.hint}</small>
              </span>
            </label>
          ))}
        </div>
      </fieldset>
      <div className={kindStyles.shortcuts}>
        <button type="submit" disabled={pending || kinds.length === 0}>
          {pending ? "Salvando..." : "Salvar contador"}
        </button>
        {state.saved && !pending && <span className={styles.success}>Contador salvo.</span>}
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** "Enviar agora": escolhe o mês e manda (ou manda de novo). */
export function SendNowForm({ company, today }: { company: AccountantCompany; today: string }) {
  const [state, action, pending] = useActionState<AccountantFormState, FormData>(sendNow, {});
  const months = monthOptions(today);
  const [month, setMonth] = useState(months[1]);
  // Um envio do mesmo mês de cada vez.
  const busy = company.dispatches.some((row) => OPEN.has(row.status) && row.period.slice(0, 7) === month);
  const ready = company.accountant !== null && company.senders.length > 0;

  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="companyId" value={company.id} />
      <div className={kindStyles.shortcuts}>
        <label>
          Mês{" "}
          <select name="month" value={month} onChange={(event) => setMonth(event.target.value)}>
            {months.map((item, index) => (
              <option key={item} value={item}>{monthText(item)}{index === 0 ? " (até hoje)" : ""}</option>
            ))}
          </select>
        </label>
        <button type="submit" disabled={pending || busy || !ready}>
          {pending ? "Pedindo..." : "Enviar agora"}
        </button>
      </div>
      {!ready && <p className={styles.hint}>Salve o contador e configure o e-mail de uma filial desta empresa para poder enviar.</p>}
      {busy && <p className={styles.hint}>O envio deste mês está em andamento.</p>}
      {state.queued && !busy && <p className={styles.success}>Envio pedido. Acompanhe na lista abaixo.</p>}
      <ErrorNotice error={state.error} />
    </form>
  );
}
