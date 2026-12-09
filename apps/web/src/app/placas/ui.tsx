"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { type CardState, createCards, updateCard } from "./actions";

/** Cadastro de uma plaquinha ou de uma faixa, com um nome opcional (ex.: a cor). */
export function NewCardsForm({ branchId }: { branchId: string }) {
  const [state, action, pending] = useActionState<CardState, FormData>(createCards, {});
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="branchId" value={branchId} />
      <label>
        Da plaquinha
        <input name="from" required inputMode="numeric" pattern="[0-9]{1,4}" size={6} placeholder="1" />
      </label>
      <label>
        Até a (opcional)
        <input name="to" inputMode="numeric" pattern="[0-9]{1,4}" size={6} placeholder="50" />
      </label>
      <label>
        Nome (opcional)
        <input name="label" maxLength={40} size={18} placeholder="Ex.: Azul" />
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Cadastrando..." : "Cadastrar"}
      </button>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}

export interface QuoteCard {
  id: string;
  number: number;
  label: string | null;
  active: boolean;
  open_quote: { code: string; quoted_at: string; seller_name: string } | null;
}

/** Renomear, ligar ou desligar e excluir uma plaquinha. */
export function CardActions({ card }: { card: QuoteCard }) {
  const [editing, setEditing] = useState(false);
  const [state, action, pending] = useActionState<CardState, FormData>(updateCard, {});
  return (
    <div className={styles.inline}>
      {editing ? (
        <form action={action} className={styles.inline} onSubmit={() => setEditing(false)}>
          <input type="hidden" name="id" value={card.id} />
          <label>
            Nome
            <input name="label" maxLength={40} size={16} defaultValue={card.label ?? ""} />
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
            <input type="hidden" name="id" value={card.id} />
            <input type="hidden" name="label" value={card.label ?? ""} />
            <input type="hidden" name="active" value={String(!card.active)} />
            <button type="submit" disabled={pending}>
              {card.active ? "Desligar" : "Ligar"}
            </button>
          </form>
          <form
            action={action}
            onSubmit={(event) => {
              if (!window.confirm(`Excluir a plaquinha ${card.number}?`)) event.preventDefault();
            }}
          >
            <input type="hidden" name="id" value={card.id} />
            <input type="hidden" name="label" value={card.label ?? ""} />
            <input type="hidden" name="delete" value="true" />
            <button type="submit" disabled={pending}>
              Excluir
            </button>
          </form>
        </>
      )}
      {state.error && <ErrorNotice error={state.error} />}
    </div>
  );
}
