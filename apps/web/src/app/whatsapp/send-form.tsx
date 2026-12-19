"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { sendToRecipient, type WhatsappState } from "./actions";

/** Texto livre para uma pessoa. O botão abre o campo; o texto fica na tela se o envio for recusado. */
export function SendForm({
  target,
  id,
  branches,
}: {
  target: "customer" | "supplier";
  id: string;
  branches: { branch_id: string; branch_name: string; connected: boolean }[];
}) {
  const [open, setOpen] = useState(false);
  const [text, setText] = useState("");
  const [branchId, setBranchId] = useState((branches.find((branch) => branch.connected) ?? branches[0]).branch_id);
  const [state, run, pending] = useActionState<WhatsappState, FormData>(async (previous, form) => {
    const result = await sendToRecipient(previous, form);
    if (result.done) {
      setText("");
      setOpen(false);
    }
    return result;
  }, {});
  const chosen = branches.find((branch) => branch.branch_id === branchId);

  if (!open) {
    return (
      <div className={styles.stack}>
        <div>
          <button type="button" onClick={() => setOpen(true)}>
            Enviar WhatsApp
          </button>
        </div>
        {state.done && (
          <p className={styles.success} role="status">
            Mensagem na fila. Ela sai no ritmo e no horário de envio da filial.
          </p>
        )}
      </div>
    );
  }
  return (
    <form action={run} className={styles.stack} autoComplete="off">
      <input type="hidden" name="target" value={target} />
      <input type="hidden" name="recipientId" value={id} />
      {branches.length > 1 ? (
        <label>
          Enviar pela filial
          <select name="branchId" value={branchId} onChange={(event) => setBranchId(event.target.value)}>
            {branches.map((branch) => (
              <option key={branch.branch_id} value={branch.branch_id}>
                {branch.branch_name}
                {branch.connected ? "" : " (desconectado)"}
              </option>
            ))}
          </select>
        </label>
      ) : (
        <input type="hidden" name="branchId" value={branchId} />
      )}
      {chosen && !chosen.connected && (
        <p className={styles.hint}>O número desta filial está desconectado: a mensagem espera na fila por até 48 horas.</p>
      )}
      <label>
        Mensagem
        <textarea
          data-keep-case
          name="text"
          required
          autoFocus
          maxLength={4096}
          rows={4}
          value={text}
          onChange={(event) => setText(event.target.value)}
        />
      </label>
      <div className={styles.actions}>
        <button type="submit" disabled={pending || text.trim() === ""}>
          {pending ? "Colocando na fila..." : "Enviar"}
        </button>
        <button type="button" disabled={pending} onClick={() => setOpen(false)}>
          Cancelar
        </button>
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}
