"use client";

import { useActionState, useRef, useState } from "react";
import type { ExpenseOptions } from "../despesas/format";
import { ScheduleForm } from "../despesas-programadas/ui";
import { ErrorNotice } from "../error-notice";
import dialogs from "../notas/entrada.module.css";
import styles from "../terminais/page.module.css";
import { type ExemptionState, setExemption } from "./actions";
import { expenseDetail, nextMonth, type OnboardingBranch, type OnboardingExpense, STATUS_LABEL } from "./logic";
import own from "./onboarding.module.css";
import { ReasonInput } from "../shell/reason-input";

const TONE: Record<OnboardingExpense["status"], string> = {
  current: styles.active,
  ending: styles.pending,
  exempt: styles.offline,
  missing: styles.revoked,
};

/** As despesas obrigatórias de uma filial, com o que fazer em cada uma. */
export function ExpenseItems({ branch, options, month }: { branch: OnboardingBranch; options: ExpenseOptions; month: string }) {
  return (
    <ul className={own.items}>
      {branch.expenses.map((item) => (
        <ExpenseItem key={item.type_id} branch={branch} item={item} options={options} month={month} />
      ))}
    </ul>
  );
}

function ExpenseItem({ branch, item, options, month }: { branch: OnboardingBranch; item: OnboardingExpense; options: ExpenseOptions; month: string }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [mode, setMode] = useState<"schedule" | "exempt" | null>(null);
  const [state, action, pending] = useActionState<ExemptionState, FormData>(setExemption, {});
  const open = (next: "schedule" | "exempt") => {
    setMode(next);
    dialog.current?.showModal();
  };
  const hidden = (
    <>
      <input type="hidden" name="branch" value={branch.id} />
      <input type="hidden" name="type" value={item.type_id} />
    </>
  );
  const titleId = `despesa-${item.type_id}`;
  const canSchedule = item.status === "missing" || item.status === "ending";
  return (
    <li className={own.item}>
      <div>
        <strong>{item.type_name}</strong>
        <p>{expenseDetail(item)}</p>
        {mode === null && state.error && <ErrorNotice error={state.error} />}
      </div>
      <span>
        <span className={`${styles.badge} ${TONE[item.status]}`}>{STATUS_LABEL[item.status]}</span>
      </span>
      <div className={own.itemActions}>
        {canSchedule && (
          <button type="button" onClick={() => open("schedule")}>
            {item.status === "ending" ? "Renovar" : "Cadastrar"}
          </button>
        )}
        {item.status === "missing" && (
          <button type="button" onClick={() => open("exempt")}>
            Não se aplica
          </button>
        )}
        {item.status === "exempt" && (
          <form action={action}>
            {hidden}
            <button type="submit" disabled={pending}>
              Voltar a exigir
            </button>
          </form>
        )}
      </div>
      {canSchedule && (
        <dialog
          ref={dialog}
          className={`${dialogs.dialog} ${mode === "schedule" ? own.wide : ""}`}
          aria-labelledby={titleId}
          onClose={() => setMode(null)}
        >
          {/* O conteúdo só existe com a janela aberta: cada abertura começa com o formulário limpo. */}
          {mode === "schedule" && (
            <div className={dialogs.dialogBody}>
              <h2 id={titleId}>
                {item.type_name} de {branch.name}
              </h2>
              <p className={dialogs.dialogHint}>
                Se outra filial paga esta conta, troque a filial que paga e inclua {branch.name} no rateio.
              </p>
              <ScheduleForm
                options={options}
                month={item.status === "ending" && item.ends_on ? nextMonth(item.ends_on) : month}
                preset={{ type: item.type_id, branch: branch.id }}
              />
              <div className={dialogs.dialogActions}>
                <button type="button" onClick={() => dialog.current?.close()}>
                  Fechar
                </button>
              </div>
            </div>
          )}
          {mode === "exempt" && (
            <form action={action} className={dialogs.dialogBody}>
              <h2 id={titleId}>
                {item.type_name} não se aplica a {branch.name}?
              </h2>
              <p className={dialogs.dialogHint}>O aviso desta despesa para de aparecer para a filial. Dá para voltar a exigir depois.</p>
              {hidden}
              <label>
                Motivo
                <ReasonInput place="onboarding.exempt" required autoFocus placeholder="Ex.: imóvel próprio" />
              </label>
              {state.error && <ErrorNotice error={state.error} />}
              <div className={dialogs.dialogActions}>
                <button type="button" onClick={() => dialog.current?.close()} disabled={pending}>
                  Voltar
                </button>
                <button type="submit" disabled={pending}>
                  {pending ? "Gravando..." : "Dispensar"}
                </button>
              </div>
            </form>
          )}
        </dialog>
      )}
    </li>
  );
}
