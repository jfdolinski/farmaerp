"use client";

import { useActionState, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import dialogs from "../notas/entrada.module.css";
import styles from "../terminais/page.module.css";
import {
  type CardEvent,
  cardHistory,
  type CardState,
  type CheckPreview,
  confirmCheck,
  createCards,
  previewCheck,
  setCondition,
  updateCard,
} from "./actions";
import { type CardStatus, dateTimeText, EVENT_LABEL, formatNumbers } from "./logic";
import own from "./placas.module.css";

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
        {pending ? "Lançando..." : "Lançar"}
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
  state: CardStatus;
  note: string | null;
  marked_at: string | null;
  marked_by: string | null;
  open_quote: { code: string; quoted_at: string; expires_at: string; seller_name: string } | null;
}

/** Conferência: a pessoa digita as que estão na loja, vê o que falta e confirma. */
export function CheckForm({ branchId }: { branchId: string }) {
  const [text, setText] = useState("");
  const [preview, setPreview] = useState<CheckPreview | null>(null);
  const [state, setState] = useState<CardState>({});
  const [pending, start] = useTransition();
  const look = () =>
    start(async () => {
      setState({});
      const result = await previewCheck(branchId, text);
      setPreview(result.preview ?? null);
      if (result.error) setState({ error: result.error });
    });
  const confirm = (missing: string[]) =>
    start(async () => {
      const result = await confirmCheck(branchId, text, missing);
      setState(result);
      if (result.error) return;
      setPreview(null);
      setText("");
    });
  const missing = preview?.missing ?? [];
  return (
    <section className={styles.card}>
      <h2>Conferir as plaquinhas</h2>
      <form
        className={styles.stack}
        onSubmit={(event) => {
          event.preventDefault();
          look();
        }}
      >
        <label>
          Quais estão na loja agora?
          <textarea
            className={own.checkText}
            required
            rows={2}
            placeholder="Ex.: 1-30, 32, 35"
            value={text}
            onChange={(event) => {
              setText(event.target.value);
              setPreview(null);
              setState({});
            }}
          />
        </label>
        {!preview && (
          <div>
            <button type="submit" disabled={pending}>
              {pending ? "Conferindo..." : "Ver o que falta"}
            </button>
          </div>
        )}
      </form>
      {preview && (
        <div className={own.result} role="status">
          <p>
            {missing.length === 0 ? (
              <strong>Nenhuma plaquinha faltando.</strong>
            ) : (
              <>
                <strong>{missing.length === 1 ? "Falta 1 plaquinha:" : `Faltam ${missing.length} plaquinhas:`}</strong>{" "}
                {formatNumbers(missing.map((card) => card.number))}
              </>
            )}
          </p>
          <p className={styles.hint}>
            {preview.present === 1 ? "1 está na loja" : `${preview.present} estão na loja`}
            {preview.in_use > 0 && `; ${preview.in_use === 1 ? "1 está em uso com cliente e não conta" : `${preview.in_use} estão em uso com clientes e não contam`} como falta`}.
          </p>
          {preview.found.length > 0 && <p>Estavam perdidas e voltam a ficar disponíveis: {formatNumbers(preview.found)}</p>}
          {preview.out_of_use.length > 0 && <p>Estão na loja, mas continuam fora de uso: {formatNumbers(preview.out_of_use)}</p>}
          {preview.unknown.length > 0 && (
            <p className={styles.warning}>Não estão lançadas nesta filial e ficam de fora: {formatNumbers(preview.unknown)}</p>
          )}
          <div className={styles.inline}>
            {missing.length > 0 && (
              <button type="button" className={styles.danger} disabled={pending} onClick={() => confirm(missing.map((card) => card.id))}>
                {missing.length === 1 ? "Marcar a que falta como perdida" : `Marcar as ${missing.length} que faltam como perdidas`}
              </button>
            )}
            {preview.present > 0 && (
              <button type="button" disabled={pending} onClick={() => confirm([])}>
                Só confirmar as que estão na loja
              </button>
            )}
            <button type="button" disabled={pending} onClick={() => setPreview(null)}>
              Voltar
            </button>
          </div>
        </div>
      )}
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </section>
  );
}

type Mode = "lost" | "damaged" | "rename" | "history";

/** Está na loja, perdida, danificada, renomear, histórico e excluir. */
export function CardActions({ card }: { card: QuoteCard }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [mode, setMode] = useState<Mode | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [events, setEvents] = useState<CardEvent[] | null>(null);
  const [pending, start] = useTransition();
  const open = (next: Mode) => {
    setError(undefined);
    setMode(next);
    dialog.current?.showModal();
    if (next !== "history") return;
    setEvents(null);
    start(async () => {
      const result = await cardHistory(card.id);
      setEvents(result.events ?? null);
      setError(result.error);
    });
  };
  const run = (call: (previous: CardState, form: FormData) => Promise<CardState>, form: FormData) => {
    form.set("id", card.id);
    start(async () => {
      const result = await call({}, form);
      setError(result.error);
      if (!result.error) dialog.current?.close();
    });
  };
  const formOf = (values: Record<string, string>) => {
    const form = new FormData();
    for (const [name, value] of Object.entries(values)) form.set(name, value);
    return form;
  };
  const titleId = `plaquinha-${card.id}`;
  const title: Record<Mode, string> = {
    lost: `Marcar a plaquinha ${card.number} como perdida?`,
    damaged: `Marcar a plaquinha ${card.number} como danificada?`,
    rename: `Renomear a plaquinha ${card.number}`,
    history: `Histórico da plaquinha ${card.number}`,
  };
  return (
    <div className={own.rowActions}>
      {card.state !== "available" && card.state !== "in_use" && (
        <button type="button" disabled={pending} onClick={() => run(setCondition, formOf({ condition: "ok" }))}>
          Está na loja
        </button>
      )}
      {card.state !== "lost" && (
        <button type="button" onClick={() => open("lost")}>
          Perdida
        </button>
      )}
      {card.state !== "damaged" && card.state !== "lost" && (
        <button type="button" onClick={() => open("damaged")}>
          Danificada
        </button>
      )}
      <button type="button" onClick={() => open("rename")}>
        Renomear
      </button>
      <button type="button" onClick={() => open("history")}>
        Histórico
      </button>
      <button
        type="button"
        disabled={pending}
        onClick={() => {
          if (window.confirm(`Excluir a plaquinha ${card.number}?`)) run(updateCard, formOf({ label: card.label ?? "", delete: "true" }));
        }}
      >
        Excluir
      </button>
      {mode === null && error && <ErrorNotice error={error} />}
      <dialog ref={dialog} className={dialogs.dialog} aria-labelledby={titleId} onClose={() => setMode(null)}>
        {/* O conteúdo só existe com a janela aberta: cada abertura começa com o campo limpo. */}
        {mode === "history" && (
          <div className={dialogs.dialogBody}>
            <h2 id={titleId}>{title.history}</h2>
            {pending && <p className={dialogs.dialogHint}>Carregando...</p>}
            {events && (
              <ul className={own.history}>
                {events.map((event, index) => (
                  <li key={index}>
                    <strong>{EVENT_LABEL[event.kind] ?? event.kind}</strong>
                    {event.note && `: ${event.note}`}
                    <small>
                      {dateTimeText(event.at)}
                      {event.user_name && `, por ${event.user_name}`}
                      {event.quote_code && `. Último orçamento: ${event.quote_code}`}
                    </small>
                  </li>
                ))}
              </ul>
            )}
            {error && <ErrorNotice error={error} />}
            <div className={dialogs.dialogActions}>
              <button type="button" onClick={() => dialog.current?.close()}>
                Fechar
              </button>
            </div>
          </div>
        )}
        {mode && mode !== "history" && (
          <form
            className={dialogs.dialogBody}
            onSubmit={(event) => {
              event.preventDefault();
              run(mode === "rename" ? updateCard : setCondition, new FormData(event.currentTarget));
            }}
          >
            <h2 id={titleId}>{title[mode]}</h2>
            {mode === "rename" ? (
              <label>
                Nome (opcional)
                <input name="label" maxLength={40} autoFocus defaultValue={card.label ?? ""} />
              </label>
            ) : (
              <>
                <p className={dialogs.dialogHint}>
                  O PDV deixa de aceitar esta plaquinha em orçamento novo. Se ela voltar, use Está na loja.
                </p>
                <input type="hidden" name="condition" value={mode} />
                <label>
                  Observação (opcional)
                  <input name="note" maxLength={200} autoFocus placeholder={mode === "lost" ? "Ex.: cliente levou" : "Ex.: quebrou"} />
                </label>
              </>
            )}
            {error && <ErrorNotice error={error} />}
            <div className={dialogs.dialogActions}>
              <button type="button" onClick={() => dialog.current?.close()} disabled={pending}>
                Voltar
              </button>
              <button type="submit" disabled={pending}>
                {pending ? "Salvando..." : mode === "rename" ? "Salvar" : mode === "lost" ? "Marcar como perdida" : "Marcar como danificada"}
              </button>
            </div>
          </form>
        )}
      </dialog>
    </div>
  );
}
