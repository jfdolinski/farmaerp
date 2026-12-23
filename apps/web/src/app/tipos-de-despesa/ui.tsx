"use client";

import { useActionState, useState } from "react";
import { type ExpenseState, saveExpenseType } from "../despesas/actions";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";

export function NewTypeForm() {
  const [state, action, pending] = useActionState<ExpenseState, FormData>(saveExpenseType, {});
  return (
    <form action={action} className={styles.inline}>
      <label>
        Novo tipo
        <input name="name" required maxLength={60} size={30} placeholder="Ex.: Seguro da loja" />
      </label>
      <label className={styles.check}>
        <input type="checkbox" name="isRequired" value="true" />
        Obrigatória para as filiais
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Criando..." : "Criar tipo"}
      </button>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}

/** Renomear, exigir das filiais e ativar ou desativar um tipo. */
export function TypeActions({ type }: { type: { id: string; name: string; is_active: boolean; is_required: boolean } }) {
  const [editing, setEditing] = useState(false);
  const [state, action, pending] = useActionState<ExpenseState, FormData>(saveExpenseType, {});
  return (
    <div className={styles.inline}>
      {editing ? (
        <form action={action} className={styles.inline} onSubmit={() => setEditing(false)}>
          <input type="hidden" name="id" value={type.id} />
          <input type="hidden" name="isActive" value={String(type.is_active)} />
          <label>
            Nome
            <input name="name" required maxLength={60} size={26} defaultValue={type.name} />
          </label>
          <button type="submit" disabled={pending}>
            Salvar
          </button>
          <button type="button" onClick={() => setEditing(false)}>
            Voltar
          </button>
        </form>
      ) : (
        <>
          <button type="button" onClick={() => setEditing(true)}>
            Renomear
          </button>
          <form action={action}>
            <input type="hidden" name="id" value={type.id} />
            <input type="hidden" name="name" value={type.name} />
            <input type="hidden" name="isActive" value={String(!type.is_active)} />
            <button type="submit" disabled={pending}>
              {type.is_active ? "Desativar" : "Ativar"}
            </button>
          </form>
          {type.is_active && (
            <form action={action}>
              <input type="hidden" name="id" value={type.id} />
              <input type="hidden" name="name" value={type.name} />
              <input type="hidden" name="isActive" value="true" />
              <input type="hidden" name="isRequired" value={String(!type.is_required)} />
              <button type="submit" disabled={pending}>
                {type.is_required ? "Deixar de exigir" : "Tornar obrigatória"}
              </button>
            </form>
          )}
        </>
      )}
      {state.error && <ErrorNotice error={state.error} />}
    </div>
  );
}
